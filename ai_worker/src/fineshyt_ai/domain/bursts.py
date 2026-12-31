"""Burst / sequence detection — CLIP cosine similarity + temporal proximity."""

from collections import defaultdict
from datetime import datetime, timezone

import numpy as np

from fineshyt_ai.config import logger
from fineshyt_ai.schemas.burst import BurstDetectRequest, BurstDetectResponse, BurstGroup

# Rows per similarity block. Bounds peak memory to roughly
# BLOCK x (BLOCK + photos-in-one-time-window) floats instead of n x n.
_BLOCK = 512


def _to_seconds(captured_at: str | None) -> float | None:
    """ISO-8601 → seconds, or None if missing/unparseable.

    Naive datetimes (what the orchestrator sends) are read as UTC; only
    differences between timestamps matter, so the zone choice is arbitrary
    as long as it is consistent.
    """
    if not captured_at:
        return None
    try:
        dt = datetime.fromisoformat(captured_at)
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt.timestamp()


def _timed_edges(X, timed_idx, t, threshold, max_gap):
    """Edges among timestamped photos, comparing only pairs within `max_gap`.

    Photos are sorted by time; for each block of rows, the only candidate
    partners are those from the block start up to the last photo within
    `max_gap` of the block's latest member. Windows slide (they are not
    disjoint chunks), so bursts that straddle a block boundary still connect.
    """
    order = np.argsort(t, kind="stable")
    idx = timed_idx[order]
    ts = t[order]
    # hi[k] = first sorted position whose time is > ts[k] + max_gap
    hi = np.searchsorted(ts, ts + max_gap, side="right")

    rows, cols = [], []
    m = len(idx)
    for s in range(0, m, _BLOCK):
        e = min(s + _BLOCK, m)
        span_end = int(hi[e - 1])
        S = X[idx[s:e]] @ X[idx[s:span_end]].T  # (e-s) x (span_end-s)

        r = np.arange(s, e)[:, None]
        c = np.arange(s, span_end)[None, :]
        mask = (c > r) & (c < hi[s:e][:, None]) & (S >= threshold)
        rr, cc = np.nonzero(mask)
        rows.append(idx[rr + s])
        cols.append(idx[cc + s])
    return rows, cols


def _untimed_edges(X, untimed_idx, threshold):
    """Edges from each photo with no timestamp to every other photo.

    A missing timestamp means "could be in any burst", so these are compared
    against the whole set: k x n work instead of n x n.
    """
    rows, cols = [], []
    for s in range(0, len(untimed_idx), _BLOCK):
        block = untimed_idx[s:s + _BLOCK]
        S = X[block] @ X.T
        S[np.arange(len(block)), block] = 0.0  # no self-edges
        rr, cc = np.nonzero(S >= threshold)
        rows.append(block[rr])
        cols.append(cc)
    return rows, cols


def detect_bursts(request: BurstDetectRequest) -> BurstDetectResponse:
    """Group visually similar + temporally close photos, pick the sharpest per group.

    Embeddings are assumed L2-normalized so `X @ X.T` is cosine similarity.
    A pair is an edge iff `cos >= similarity_threshold` AND (both have
    timestamps within `max_time_gap_seconds` OR at least one is missing
    a timestamp). The union-find is delegated to scipy.

    Only candidate pairs are scored: timestamped photos against their
    neighbours in a sliding time window, untimestamped photos against
    everything. With most photos timestamped this is close to linear
    in the number of photos instead of quadratic.
    """
    if len(request.photos) < 2:
        return BurstDetectResponse(groups=[], n_singletons=len(request.photos))

    from scipy.sparse import coo_matrix
    from scipy.sparse.csgraph import connected_components

    ids = [p.id for p in request.photos]
    sharpness = {p.id: p.sharpness_score for p in request.photos}
    X = np.asarray([p.embedding for p in request.photos], dtype=np.float32)
    n = len(request.photos)

    secs = [_to_seconds(p.captured_at) for p in request.photos]
    timed_idx = np.array([i for i, s in enumerate(secs) if s is not None], dtype=np.int64)
    untimed_idx = np.array([i for i, s in enumerate(secs) if s is None], dtype=np.int64)
    t = np.array([secs[i] for i in timed_idx], dtype=np.float64)

    threshold = request.similarity_threshold
    rows, cols = [], []
    if len(timed_idx) > 1:
        r, c = _timed_edges(X, timed_idx, t, threshold, request.max_time_gap_seconds)
        rows += r
        cols += c
    if len(untimed_idx) > 0:
        r, c = _untimed_edges(X, untimed_idx, threshold)
        rows += r
        cols += c

    row = np.concatenate(rows) if rows else np.empty(0, dtype=np.int64)
    col = np.concatenate(cols) if cols else np.empty(0, dtype=np.int64)
    adj = coo_matrix((np.ones(len(row), dtype=bool), (row, col)), shape=(n, n)).tocsr()
    _n_components, labels = connected_components(adj, directed=False)

    groups_map: dict[int, list[int]] = defaultdict(list)
    for idx, label in enumerate(labels):
        groups_map[int(label)].append(ids[idx])

    burst_groups: list[BurstGroup] = []
    group_id = 0
    for _label, member_ids in sorted(groups_map.items()):
        if len(member_ids) < 2:
            continue
        best_id = max(member_ids, key=lambda pid: sharpness.get(pid, 0))
        burst_groups.append(BurstGroup(
            group_id=group_id,
            photo_ids=member_ids,
            best_pick_id=best_id,
            best_pick_sharpness=sharpness.get(best_id, 0),
            size=len(member_ids),
        ))
        group_id += 1

    n_singletons = sum(1 for member_ids in groups_map.values() if len(member_ids) == 1)

    logger.info(
        "Burst detection: %d photos (%d without timestamp) → %d bursts "
        "(%d photos in bursts), %d singletons",
        n, len(untimed_idx), len(burst_groups),
        sum(g.size for g in burst_groups), n_singletons,
    )
    return BurstDetectResponse(groups=burst_groups, n_singletons=n_singletons)
