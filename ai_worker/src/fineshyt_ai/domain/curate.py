"""LLM curation — one photo in, `PhotoMetadata` out."""

from io import BytesIO

from PIL import Image

from fineshyt_ai.config import LLM_IMAGE_EDGE
from fineshyt_ai.imaging.convert import resize_to_long_edge
from fineshyt_ai.models.llm import curate_image
from fineshyt_ai.schemas.curate import PhotoMetadata


async def curate(image_bytes: bytes, content_type: str) -> PhotoMetadata:
    """Validate the content-type and ask the LLM to fill `PhotoMetadata`.

    Raises:
        ValueError: if `content_type` isn't an `image/*` type.
        openai.APIError: on any upstream LLM failure (translated at the
            transport boundary).
    """
    if not content_type or not content_type.startswith("image/"):
        raise ValueError("File must be an image.")
    return await curate_image(shrink(image_bytes), "image/jpeg")


def shrink(image_bytes: bytes) -> bytes:
    """Re-encode as a JPEG no larger than `LLM_IMAGE_EDGE` on its long edge."""
    img = Image.open(BytesIO(image_bytes)).convert("RGB")
    out = BytesIO()
    resize_to_long_edge(img, LLM_IMAGE_EDGE).save(out, "JPEG", quality=85)
    return out.getvalue()
