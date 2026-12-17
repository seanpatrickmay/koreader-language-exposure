"""Use a deliberately configured local key before an inherited environment key."""
import os
from pathlib import Path

def openai_key(root=None):
    root = Path(root) if root else Path(__file__).resolve().parents[1]
    path = root / "local/secrets/openai-api-key"
    if path.exists():
        if path.is_symlink() or path.stat().st_mode & 0o077:
            raise ValueError("API key file must be a private regular file (chmod 600).")
        return path.read_text().strip()
    return os.environ.get("OPENAI_API_KEY", "")
