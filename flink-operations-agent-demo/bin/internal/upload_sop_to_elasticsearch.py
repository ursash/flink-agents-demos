################################################################################
#  Licensed to the Apache Software Foundation (ASF) under one
#  or more contributor license agreements.  See the NOTICE file
#  distributed with this work for additional information
#  regarding copyright ownership.  The ASF licenses this file
#  to you under the Apache License, Version 2.0 (the
#  "License"); you may not use this file except in compliance
#  with the License.  You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
#  Unless required by applicable law or agreed to in writing, software
#  distributed under the License is distributed on an "AS IS" BASIS,
#  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
#  See the License for the specific language governing permissions and
# limitations under the License.
#################################################################################
import os
from pathlib import Path
from typing import Any, Sequence

import yaml
from dotenv import find_dotenv, load_dotenv
from elasticsearch import Elasticsearch
from openai import OpenAI
from pydantic import BaseModel

# =============================================================================
# Configuration
# =============================================================================

load_dotenv(find_dotenv(usecwd=True), override=False)

ELASTICSEARCH_URL = "http://localhost:9200"
DEFAULT_OPENAI_BASE_URL = "https://api.chatfire.site/v1"
DEFAULT_EMBEDDING_MODEL = "text-embedding-3-small"
DEFAULT_EMBEDDING_DIMENSIONS = 1536
ELASTICSEARCH_INDEX = "my_documents"


def _normalize_openai_base_url(url: str | None) -> str:
    normalized = (url or DEFAULT_OPENAI_BASE_URL).rstrip("/")
    for suffix in ("/chat/completions", "/embeddings"):
        if normalized.endswith(suffix):
            normalized = normalized[: -len(suffix)]
            break
    return normalized


def _get_required_env(primary: str, *fallbacks: str) -> str:
    for key in (primary, *fallbacks):
        value = os.getenv(key)
        if value:
            return value
    msg = f"Missing required environment variable. Expected one of: {', '.join((primary, *fallbacks))}"
    raise ValueError(msg)


def _get_int_env(name: str, default: int) -> int:
    value = os.getenv(name)
    return int(value) if value else default


# =============================================================================
# Data Models
# =============================================================================

class SopDocument(BaseModel):
    """SOP document model."""

    id: str
    description: str
    metadata: dict[str, Any]
    content: str


# =============================================================================
# Clients (Singleton Pattern)
# =============================================================================

class ClientManager:
    """Manage singleton instances of external service clients."""

    _elasticsearch_client: Elasticsearch | None = None
    _openai_client: OpenAI | None = None

    @classmethod
    def get_elasticsearch_client(cls) -> Elasticsearch:
        """Get or create Elasticsearch client."""
        if cls._elasticsearch_client is None:
            cls._elasticsearch_client = Elasticsearch(ELASTICSEARCH_URL)
        return cls._elasticsearch_client

    @classmethod
    def get_openai_client(cls) -> OpenAI:
        """Get or create OpenAI-compatible client."""
        if cls._openai_client is None:
            cls._openai_client = OpenAI(
                api_key=_get_required_env("OPENAI_EMBEDDING_API_KEY", "OPENAI_API_KEY"),
                base_url=_normalize_openai_base_url(
                    os.getenv("OPENAI_EMBEDDING_API_BASE_URL") or os.getenv("OPENAI_API_BASE_URL")
                ),
                timeout=float(os.getenv("OPENAI_EMBEDDING_REQUEST_TIMEOUT", "30")),
                max_retries=_get_int_env("OPENAI_MAX_RETRIES", 3),
            )
        return cls._openai_client


# =============================================================================
# Core Functions
# =============================================================================

def load_all_sops_from_file() -> list[SopDocument]:
    """Load all SOP markdown files with YAML front matter.

    Returns:
        List of SopDocument objects parsed from markdown files.
    """
    # Get the sop directory (project_root/sop)
    current_dir = Path(__file__).parent.parent.parent / "sop"
    sops = []

    for md_file in current_dir.glob("*.md"):
        with md_file.open(encoding="utf-8") as f:
            content = f.read()

        if not content.startswith("---"):
            continue

        parts = content.split("---", 2)
        if len(parts) < 3:
            continue

        meta = yaml.safe_load(parts[1])
        document_id = meta.pop("id", md_file.stem)
        description = meta.pop("description", "")

        sops.append(
            SopDocument(
                id=document_id,
                description=description,
                metadata=meta,
                content=content,
            )
        )

    return sops


def get_embedding(
    text: str | Sequence[str],
    model: str = DEFAULT_EMBEDDING_MODEL,
    **options: Any,
) -> list[float] | list[list[float]]:
    """Get embedding vector for given text using an OpenAI-compatible API.

    Args:
        text: Single text string or sequence of texts to embed.
        model: Embedding model name.
        **options: Additional model options.

    Returns:
        Single embedding vector if text is string, otherwise list of vectors.
    """
    openai_client = ClientManager.get_openai_client()
    response = openai_client.embeddings.create(
        model=model,
        input=text,
        dimensions=options.get("dimensions"),
    )

    embeddings = [list(embedding.embedding) for embedding in response.data]
    return embeddings[0] if isinstance(text, str) else embeddings


def upload_sop_to_elasticsearch(sop: SopDocument, index_name: str = ELASTICSEARCH_INDEX) -> None:
    """Upload a single SOP document to Elasticsearch.

    Args:
        sop: SOP document to upload.
        index_name: Elasticsearch index name.
    """
    elasticsearch_client = ClientManager.get_elasticsearch_client()

    vector = get_embedding(
        sop.description,
        model=os.getenv("OPENAI_EMBEDDING_MODEL", DEFAULT_EMBEDDING_MODEL),
        dimensions=_get_int_env("OPENAI_EMBEDDING_DIMENSIONS", DEFAULT_EMBEDDING_DIMENSIONS),
    )

    elasticsearch_client.index(
        index=index_name,
        id=sop.id,
        document={
            "_content": sop.content,
            "_vector": vector,
            "_metadata": sop.metadata,
        },
    )


def upload_all_sops() -> int:
    """Upload all SOP documents to Elasticsearch.

    Returns:
        Number of documents uploaded.
    """
    sops = load_all_sops_from_file()

    for sop in sops:
        upload_sop_to_elasticsearch(sop)
        print(f"Uploaded SOP: {sop.id}")

    return len(sops)


# =============================================================================
# Main Entry Point
# =============================================================================

if __name__ == "__main__":
    uploaded_count = upload_all_sops()
    print(f"Successfully uploaded {uploaded_count} SOP documents to Elasticsearch.")
