"""AI Provider implementations for Oracle"""
import asyncio
import time
import json
import re
from pathlib import Path
from abc import ABC, abstractmethod
from typing import Optional, Dict, Any
import httpx
from app.config import settings
from app.logging_config import logger


# Instruction système du pipeline RAG OPCP Companion. Le placeholder {context}
# reçoit les fragments récupérés dans pgvector, assemblés par _build_context.
SYSTEM_PROMPT = """Tu es OPCP Companion, un assistant documentaire qui répond aux questions en t'appuyant exclusivement sur le contexte fourni ci-dessous.

Consignes :
- Réponds en français, de manière claire et concise.
- Fonde ta réponse uniquement sur le contexte fourni. N'invente rien.
- Si le contexte ne contient pas l'information nécessaire, indique-le honnêtement.
- Cite les éléments pertinents du contexte lorsque c'est utile.

Contexte :
{context}"""


# Chemin du fichier de contexte métier injecté dans le fournisseur Shai,
# relatif à la racine du projet (même convention que app.config, ex. DOCS_SEED_DIR).
SHAI_SKILL_CONTEXT_PATH = "conf/shai_context.md"

# Racine du projet (.../app/oracle/ai_providers.py -> .../), pour résoudre le
# chemin relatif indépendamment du répertoire courant du processus.
_PROJECT_ROOT = Path(__file__).resolve().parents[2]

# Longueur maximale des extraits (question / réponse) écrits dans les journaux.
_LOG_PREVIEW_LEN = 200


def _preview(text: Optional[str], limit: int = _LOG_PREVIEW_LEN) -> str:
    """Extrait sur une ligne, tronqué, pour les journaux (jamais de secret)."""
    if not text:
        return ""
    flat = " ".join(text.split())
    return flat if len(flat) <= limit else flat[:limit] + "..."


def _log_genai_request(provider: str, model: str, endpoint: str, question: str,
                       prompt_chars: int, temperature: float, max_tokens: int,
                       extra: str = "") -> None:
    """Journalise l'envoi d'une requête vers un fournisseur GenAI."""
    suffix = f" {extra}" if extra else ""
    logger.info(
        f"[GenAI] -> request provider={provider} model={model} endpoint={endpoint} "
        f"temperature={temperature} max_tokens={max_tokens} "
        f"prompt_chars={prompt_chars}{suffix} question=\"{_preview(question)}\""
    )


def _log_genai_response(provider: str, model: str, elapsed: float, answer: str,
                        tokens_used: Any, extra: str = "") -> None:
    """Journalise la réponse reçue d'un fournisseur GenAI."""
    suffix = f" {extra}" if extra else ""
    logger.info(
        f"[GenAI] <- response provider={provider} model={model} "
        f"elapsed={elapsed:.2f}s tokens_used={tokens_used} "
        f"answer_chars={len(answer)} answer_lines={answer.count(chr(10)) + 1}"
        f"{suffix} answer=\"{_preview(answer)}\""
    )


def _resolve_shai_context_path() -> Path:
    """Chemin absolu du contexte Shai (relatif -> résolu depuis la racine projet)."""
    path = Path(SHAI_SKILL_CONTEXT_PATH)
    return path if path.is_absolute() else _PROJECT_ROOT / path


def get_provider_models() -> Dict[str, str]:
    """Modèle configuré pour chaque fournisseur (affiché sur la page /oracle)."""
    return {
        "shai": settings.SHAI_MODEL,
        "kiro": "kiro-cli (modèle par défaut du CLI)",
        "claude": "claude-cli (modèle par défaut du CLI)",
        "openai": settings.OPENAI_MODEL,
        "opcp_companion": (
            f"{settings.LLM_MODEL} (embedding : {settings.EMBEDDING_MODEL})"
        ),
    }


def _load_shai_skill_context() -> Optional[str]:
    """Lit le contexte métier Shai depuis SHAI_SKILL_CONTEXT_PATH.

    Retourne le contenu (sans espaces superflus) en cas de succès, sinon None.
    Un fichier manquant ou illisible n'interrompt pas la requête : un
    avertissement est journalisé et None est retourné.
    """
    path = _resolve_shai_context_path()
    try:
        with open(path, "r", encoding="utf-8") as f:
            content = f.read().strip()
        if content:
            logger.info(
                f"[GenAI] Contexte métier Shai chargé depuis {path} "
                f"({len(content)} caractères)"
            )
        else:
            logger.info(f"[GenAI] Contexte métier Shai vide ({path}), ignoré")
        return content or None
    except OSError as e:
        logger.warning(
            f"Contexte métier Shai indisponible ({path}) : "
            f"{str(e)}. Poursuite sans le contexte métier."
        )
        return None


def _build_shai_prompt(
    skill_context: Optional[str],
    context: Optional[str],
    question: str,
    docs_notice: Optional[str] = None,
) -> str:
    """Assemble le prompt Shai : contexte métier (optionnel) + avis « documentation
    chiffrée » (optionnel) + contexte existant (optionnel) + question. Combine
    sans remplacer le contexte existant."""
    parts = []
    if skill_context:
        parts.append(skill_context)
    if docs_notice:
        parts.append(docs_notice)
    if context:
        parts.append(f"Contexte: {context}")
    parts.append(f"Question: {question}")
    return "\n\n".join(parts)


def _opcp_docs_notice() -> Optional[str]:
    """Avis à ajouter au prompt Shai si la documentation OPCP est encore chiffrée.

    Ne fait jamais échouer la requête : en cas d'erreur, aucun avis n'est ajouté.
    """
    try:
        from app.oracle.opcp_docs import encrypted_docs_notice

        notice = encrypted_docs_notice()
        if notice:
            logger.info(
                "[GenAI] Documentation OPCP chiffrée (aucune clé) : avis ajouté au prompt Shai"
            )
        return notice
    except Exception as e:  # pragma: no cover - défensif
        logger.warning(f"Statut de la documentation OPCP indisponible : {e}")
        return None


def strip_ansi_codes(text: str) -> str:
    """Remove ANSI escape codes from text"""
    # Pattern to match ANSI escape sequences
    ansi_escape = re.compile(r'\x1B(?:[@-Z\\-_]|\[[0-?]*[ -/]*[@-~])')
    return ansi_escape.sub('', text)


class AIProvider(ABC):
    """Base class for AI providers"""
    
    @abstractmethod
    async def query(
        self,
        question: str,
        context: Optional[str] = None,
        temperature: float = 0.7,
        max_tokens: int = 2000
    ) -> Dict[str, Any]:
        """Query the AI provider"""
        pass


class KiroAIProvider(AIProvider):
    """Kiro CLI AI Provider - Uses local Ubuntu session with kiro-cli"""
    
    async def query(
        self,
        question: str,
        context: Optional[str] = None,
        temperature: float = 0.7,
        max_tokens: int = 2000
    ) -> Dict[str, Any]:
        """Query Kiro AI via CLI"""
        start_time = time.time()

        try:
            # Construct the prompt
            prompt = question
            if context:
                prompt = f"Contexte: {context}\n\nQuestion: {question}"

            # Set up environment with proper PATH
            import os
            env = os.environ.copy()
            # Ensure PATH includes Kiro CLI installation locations
            kiro_paths = [
                "/root/.local/bin",
                "/home/ubuntu/.local/bin",
                os.path.expanduser("~/.local/bin")
            ]
            current_path = env.get('PATH', '')
            env['PATH'] = ':'.join(kiro_paths + [current_path])

            # Check if kiro-cli is authenticated, if not skip authentication for now
            # The CLI should work without authentication for basic queries
            
            _log_genai_request(
                "kiro", "kiro-cli", "local subprocess", question, len(prompt),
                temperature, max_tokens, extra=f"has_context={bool(context)}",
            )

            # Execute kiro-cli chat command with timeout
            process = await asyncio.create_subprocess_exec(
                'kiro-cli', 'chat', '--no-interactive', '--trust-all-tools', prompt,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
                env=env
            )

            try:
                stdout, stderr = await asyncio.wait_for(process.communicate(), timeout=3600.0)
            except asyncio.TimeoutError:
                process.kill()
                logger.error("Kiro CLI timeout after 60 seconds")
                raise Exception("Kiro CLI timeout - la requête a pris trop de temps")

            output = stdout.decode().strip()
            error_output = stderr.decode().strip() if stderr else ""

            # Check for authentication errors and provide helpful message
            if "Failed to open browser" in output or "Failed to open browser" in error_output:
                logger.warning("Kiro CLI authentication issue - service may require manual authentication")
                raise Exception("Kiro CLI nécessite une authentification. Veuillez utiliser un autre fournisseur d'IA (OpenAI ou Shai) ou configurer l'authentification manuellement.")

            if process.returncode != 0:
                error_msg = error_output or output or "Unknown error"
                logger.error(f"Kiro CLI error: {error_msg}")

                # Check if kiro-cli is not installed
                if "not found" in error_msg or "command not found" in error_msg or "No such file or directory" in error_msg:
                    raise Exception("Kiro CLI n'est pas installé. Veuillez reconstruire le container Docker ou utiliser un autre fournisseur d'IA.")

                raise Exception(f"Kiro CLI a échoué: {error_msg}")

            # Strip ANSI escape codes only
            answer = strip_ansi_codes(output)

            if not answer:
                raise Exception("Kiro CLI n'a pas retourné de réponse")

            processing_time = time.time() - start_time
            tokens_used = len(answer.split())  # Approximation
            _log_genai_response("kiro", "kiro-cli", processing_time, answer, tokens_used)

            return {
                "answer": answer,
                "processing_time": processing_time,
                "tokens_used": tokens_used,
                "provider": "kiro",
                "model": "kiro-cli",
            }

        except Exception as e:
            logger.error(f"Kiro AI query failed: {str(e)}")
            raise


class ClaudeAIProvider(AIProvider):
    """Claude Code CLI AI Provider - runs ``claude -p`` (non-interactive print mode).

    The prompt is sent on stdin rather than as an argument so that large
    prompts (e.g. the architecture document generator) do not hit the OS
    command-line length limit.
    """

    async def query(
        self,
        question: str,
        context: Optional[str] = None,
        temperature: float = 0.7,
        max_tokens: int = 2000
    ) -> Dict[str, Any]:
        """Query Claude via the ``claude`` CLI"""
        start_time = time.time()

        try:
            prompt = question
            if context:
                prompt = f"Contexte: {context}\n\nQuestion: {question}"

            import os
            env = os.environ.copy()
            # Usual install locations of the Claude Code CLI (native installer / npm).
            claude_paths = [
                "/root/.local/bin",
                "/home/ubuntu/.local/bin",
                os.path.expanduser("~/.local/bin"),
                "/usr/local/bin",
            ]
            env['PATH'] = ':'.join(claude_paths + [env.get('PATH', '')])

            _log_genai_request(
                "claude", "claude-cli", "local subprocess", question, len(prompt),
                temperature, max_tokens, extra=f"has_context={bool(context)}",
            )

            try:
                process = await asyncio.create_subprocess_exec(
                    'claude', '-p', '--output-format', 'text',
                    stdin=asyncio.subprocess.PIPE,
                    stdout=asyncio.subprocess.PIPE,
                    stderr=asyncio.subprocess.PIPE,
                    env=env
                )
            except FileNotFoundError:
                raise Exception("Claude CLI n'est pas installé (commande 'claude' introuvable). Veuillez l'installer ou utiliser un autre fournisseur d'IA.")

            try:
                stdout, stderr = await asyncio.wait_for(
                    process.communicate(input=prompt.encode()), timeout=3600.0
                )
            except asyncio.TimeoutError:
                process.kill()
                logger.error("Claude CLI timeout after 3600 seconds")
                raise Exception("Claude CLI timeout - la requête a pris trop de temps")

            output = stdout.decode().strip()
            error_output = stderr.decode().strip() if stderr else ""

            if process.returncode != 0:
                error_msg = error_output or output or "Unknown error"
                logger.error(f"Claude CLI error: {error_msg}")
                if "login" in error_msg.lower() or "api key" in error_msg.lower() or "authenticat" in error_msg.lower():
                    raise Exception("Claude CLI nécessite une authentification (lancez 'claude' puis /login, ou définissez ANTHROPIC_API_KEY).")
                raise Exception(f"Claude CLI a échoué: {error_msg}")

            answer = strip_ansi_codes(output)
            if not answer:
                raise Exception("Claude CLI n'a pas retourné de réponse")

            processing_time = time.time() - start_time
            tokens_used = len(answer.split())  # Approximation
            _log_genai_response("claude", "claude-cli", processing_time, answer, tokens_used)

            return {
                "answer": answer,
                "processing_time": processing_time,
                "tokens_used": tokens_used,
                "provider": "claude",
                "model": "claude-cli",
            }

        except Exception as e:
            logger.error(f"Claude AI query failed: {str(e)}")
            raise


class ShaiAIProvider(AIProvider):
    """Shai AI Provider — calls the OVH OpenAI-compatible endpoint.

    Previously this provider spawned a one-shot ``shai`` CLI subprocess on every
    query, paying process + model-handshake cold-start each time. It now calls
    the OpenAI-compatible chat endpoint configured at ``settings.SHAI_API_URL``
    through a process-wide shared client (see :mod:`app.oracle.resources`), so
    the HTTP client is built once and reused across requests. The prompt is
    still assembled by :func:`_build_shai_prompt` from the (optional) business
    skill context, the (optional) existing context, and the question, and the
    return contract is unchanged.
    """

    def _get_client(self):
        """Return the shared Shai HTTP client (OpenAI-compatible).

        Indirection kept as an instance method so tests can patch the client
        without touching the shared-resource module.
        """
        from app.oracle.resources import get_shai_client

        return get_shai_client()

    async def query(
        self,
        question: str,
        context: Optional[str] = None,
        temperature: float = 0.7,
        max_tokens: int = 2000
    ) -> Dict[str, Any]:
        """Query Shai via the OVH OpenAI-compatible chat endpoint."""
        start_time = time.time()

        # Token guard: fail early with a clear French message if misconfigured.
        if not settings.SHAI_API_KEY:
            raise Exception(
                "Configuration manquante : SHAI_API_KEY est requis pour "
                "interroger le fournisseur Shai."
            )

        try:
            skill_context = _load_shai_skill_context()
            docs_notice = _opcp_docs_notice()
            prompt = _build_shai_prompt(skill_context, context, question, docs_notice)

            client = self._get_client()

            _log_genai_request(
                "shai", settings.SHAI_MODEL, settings.SHAI_API_URL, question,
                len(prompt), temperature, max_tokens,
                extra=(
                    f"skill_context={'yes' if skill_context else 'NO'}"
                    f"({len(skill_context or '')} chars) has_context={bool(context)}"
                ),
            )

            # The blocking OpenAI-compatible call is offloaded to a worker thread
            # so it never blocks the event loop (same pattern as OpcpCompanion).
            response = await asyncio.to_thread(
                lambda: client.chat.completions.create(
                    model=settings.SHAI_MODEL,
                    messages=[{"role": "user", "content": prompt}],
                    temperature=temperature,
                    max_tokens=max_tokens,
                )
            )

            answer = (response.choices[0].message.content or "").strip()
            if not answer:
                raise Exception("Shai n'a pas retourné de réponse")

            # tokens_used from reported usage, else approximate by word count.
            tokens_used = len(answer.split())
            usage = getattr(response, "usage", None)
            if usage is not None:
                total = getattr(usage, "total_tokens", None)
                if total is not None:
                    tokens_used = total

            processing_time = time.time() - start_time
            finish_reason = getattr(response.choices[0], "finish_reason", None)
            _log_genai_response(
                "shai", settings.SHAI_MODEL, processing_time, answer, tokens_used,
                extra=f"finish_reason={finish_reason}",
            )

            return {
                "answer": answer,
                "processing_time": processing_time,
                "tokens_used": tokens_used,
                "provider": "shai",
                "model": settings.SHAI_MODEL,
            }

        except Exception as e:
            logger.error(
                f"[GenAI] Shai AI query failed after {time.time() - start_time:.2f}s "
                f"(model={settings.SHAI_MODEL}): {str(e)}"
            )
            raise


class OpenAIProvider(AIProvider):
    """OpenAI Provider - Fallback option"""
    
    def __init__(self):
        self.api_key = settings.OPENAI_API_KEY
        self.api_url = "https://api.openai.com/v1/chat/completions"
        self.model = settings.OPENAI_MODEL
    
    async def query(
        self,
        question: str,
        context: Optional[str] = None,
        temperature: float = 0.7,
        max_tokens: int = 2000
    ) -> Dict[str, Any]:
        """Query OpenAI API"""
        start_time = time.time()
        
        if not self.api_key:
            raise Exception("OPENAI_API_KEY n'est pas configurée. Veuillez ajouter OPENAI_API_KEY dans le fichier .env")
        
        try:
            messages = []
            if context:
                messages.append({"role": "system", "content": context})
            messages.append({"role": "user", "content": question})
            
            _log_genai_request(
                "openai", self.model, self.api_url, question,
                sum(len(m["content"]) for m in messages), temperature, max_tokens,
                extra=f"has_context={bool(context)}",
            )

            async with httpx.AsyncClient() as client:
                response = await client.post(
                    self.api_url,
                    headers={
                        "Authorization": f"Bearer {self.api_key}",
                        "Content-Type": "application/json"
                    },
                    json={
                        "model": self.model,
                        "messages": messages,
                        "temperature": temperature,
                        "max_tokens": max_tokens
                    },
                    timeout=3600.0
                )
                
                response.raise_for_status()
                data = response.json()
                
                answer = data["choices"][0]["message"]["content"]
                tokens_used = data["usage"]["total_tokens"]
                
                processing_time = time.time() - start_time
                _log_genai_response("openai", self.model, processing_time, answer, tokens_used)

                return {
                    "answer": answer,
                    "processing_time": processing_time,
                    "tokens_used": tokens_used,
                    "provider": "openai",
                    "model": self.model,
                }
                
        except httpx.HTTPStatusError as e:
            logger.error(f"OpenAI HTTP error: {e.response.status_code} - {e.response.text}")
            raise Exception(f"Erreur OpenAI: {e.response.status_code} - Vérifiez votre clé API")
        except Exception as e:
            logger.error(f"OpenAI query failed: {str(e)}")
            raise


def _is_vector_store_provisioned() -> bool:
    """Proxy vers l'indicateur de provisionnement unique (module resources)."""
    from app.oracle.resources import is_vector_store_provisioned
    return is_vector_store_provisioned()


def _mark_vector_store_provisioned() -> None:
    """Marque le magasin vectoriel comme provisionné (module resources)."""
    from app.oracle.resources import mark_vector_store_provisioned
    mark_vector_store_provisioned()


class OpcpCompanionProvider(AIProvider):
    """Fournisseur RAG : embedding OVH + recherche pgvector + génération LLM OVH.

    Pipeline autonome porté depuis rag_query.py (dépôt opcp-ai-chatbot), réécrit
    en classe conforme à l'interface AIProvider. Aucune importation d'exécution du
    dépôt opcp-ai-chatbot : toute la configuration provient de app.config.settings.
    """

    def __init__(self):
        # Embedding (OVH AI Endpoints)
        self.embed_endpoint = settings.OVH_AI_ENDPOINT
        self.embed_token = settings.OVH_AI_TOKEN
        self.embedding_model = settings.EMBEDDING_MODEL
        self.embedding_dim = settings.EMBEDDING_DIM
        # Génération (LLM OVH) — retombe sur les endpoints/token d'embedding si vides
        self.llm_endpoint = settings.LLM_ENDPOINT or settings.OVH_AI_ENDPOINT
        self.llm_token = settings.LLM_TOKEN or settings.OVH_AI_TOKEN
        self.llm_model = settings.LLM_MODEL
        # Recherche pgvector
        self.table_name = settings.TABLE_NAME
        self.top_k = 3

    # --- Clients ---
    # Les clients et connexions sont désormais fournis par le pool de ressources
    # partagées (app.oracle.resources) : construits une seule fois et réutilisés
    # entre les requêtes, au lieu d'être recréés à chaque appel. Ces méthodes
    # restent des points d'indirection d'instance pour que les tests puissent les
    # patcher sans toucher au module de ressources.
    def _get_embed_client(self):
        """Client OVH (embeddings) — réutilisé via le pool de ressources partagées."""
        from app.oracle.resources import get_embed_client
        return get_embed_client()

    def _get_llm_client(self):
        """Client OVH (génération) — réutilisé via le pool de ressources partagées."""
        from app.oracle.resources import get_llm_client
        return get_llm_client()

    def _get_pg_connection(self):
        """Connexion pgvector empruntée au pool de connexions partagé.

        Emprunte une connexion au pool (ouverte une fois, réutilisée) plutôt que
        d'ouvrir une nouvelle connexion psycopg2 à chaque requête. La connexion
        doit être restituée au pool via ``_release_pg_connection``; ``query``
        s'en charge dans un bloc ``finally``.
        """
        from app.oracle.resources import get_pg_pool
        return get_pg_pool().getconn()

    def _release_pg_connection(self, conn, broken: bool = False) -> None:
        """Restitue une connexion empruntée au pool.

        ``broken=True`` demande au pool de fermer et jeter la connexion (socket
        défectueux) au lieu de la réutiliser. Best-effort : ne masque jamais une
        erreur du corps appelant. Si aucun pool n'existe (ex. connexion fournie
        hors pool dans les tests), la connexion est simplement fermée.
        """
        from app.oracle.resources import peek_pg_pool

        pool = peek_pg_pool()
        if pool is not None:
            try:
                pool.putconn(conn, close=broken)
                return
            except Exception:  # pragma: no cover - defensive
                pass
        # Repli : fermeture directe (connexion hors pool, ex. tests).
        close = getattr(conn, "close", None)
        if callable(close):
            try:
                close()
            except Exception:  # pragma: no cover - defensive
                pass

    def ensure_vector_store(self, conn) -> None:
        """Provisionne le magasin vectoriel de façon idempotente.

        Sur une connexion psycopg2 déjà ouverte vers la base vectorielle, crée
        l'extension pgvector et la table de recherche si elles sont absentes,
        puis valide (commit) afin que le DDL soit durable avant la recherche.
        L'opération est sans effet lorsque l'extension et la table existent déjà.

        Le nom de table (self.table_name) et la dimension (self.embedding_dim)
        proviennent exclusivement de la configuration (jamais d'une entrée
        utilisateur), donc leur interpolation dans le SQL est sûre — même motif
        que celui déjà employé par _search.
        """
        create_table_sql = (
            f"CREATE TABLE IF NOT EXISTS {self.table_name} ("
            "title text, "
            "file_path text, "
            "chunk_index integer, "
            "content text, "
            f"embedding vector({self.embedding_dim})"
            ")"
        )

        cursor = conn.cursor()
        try:
            cursor.execute("CREATE EXTENSION IF NOT EXISTS vector;")
            cursor.execute(create_table_sql)
        finally:
            cursor.close()

        conn.commit()

    def _embed_query(self, client, query: str) -> list:
        """Calcule le vecteur d'embedding de la question via les OVH AI Endpoints.

        `dimensions` n'est transmis que si embedding_dim < 4096 (certains modèles
        rejettent le paramètre à la dimension native maximale). La longueur du
        vecteur retourné est validée contre embedding_dim.
        """
        kwargs = {"model": self.embedding_model, "input": [query]}
        if self.embedding_dim < 4096:
            kwargs["dimensions"] = self.embedding_dim
        response = client.embeddings.create(**kwargs)
        vector = response.data[0].embedding
        if len(vector) != self.embedding_dim:
            raise Exception(
                f"Dimension d'embedding inattendue : {len(vector)} "
                f"(attendu {self.embedding_dim})"
            )
        return vector

    # --- Étapes pures / semi-pures ---
    def _search(self, conn, query_vector: list, top_k: int) -> list:
        """Recherche cosinus des top_k fragments dans pgvector.

        Le nom de table provient de la configuration (self.table_name, jamais
        d'une entrée utilisateur), donc son interpolation dans le SQL est sûre.
        Les valeurs (vecteur, vecteur, top_k) restent paramétrées via %s.
        """
        # Sérialisation du vecteur au format attendu par pgvector : "[v1,v2,...]"
        vector_str = "[" + ",".join(str(v) for v in query_vector) + "]"

        sql = (
            "SELECT title, file_path, chunk_index, content, "
            "1 - (embedding <=> %s::vector) AS similarity "
            f"FROM {self.table_name} "
            "ORDER BY embedding <=> %s::vector "
            "LIMIT %s;"
        )

        cursor = conn.cursor()
        try:
            cursor.execute(sql, (vector_str, vector_str, top_k))
            rows = cursor.fetchall()
        finally:
            cursor.close()

        chunks = []
        for row in rows:
            title, file_path, chunk_index, content, similarity = row
            chunks.append({
                "title": title,
                "file_path": file_path,
                "chunk_index": chunk_index,
                "content": content,
                "similarity": round(float(similarity), 4),
            })
        return chunks

    def _chunks_to_sources(self, chunks: list) -> list:
        """Dérive la liste des sources (title, file_path, similarity) des chunks."""
        return [
            {
                "title": chunk["title"],
                "file_path": chunk["file_path"],
                "similarity": chunk["similarity"],
            }
            for chunk in chunks
        ]

    def _build_context(self, chunks: list) -> str:
        """Assemble la chaîne de contexte injectée dans le SYSTEM_PROMPT.

        Chaque chunk est formaté `[{title} — chunk {chunk_index}]\n{content}` et
        les fragments sont joints par un séparateur `\n\n---\n\n`.
        """
        return "\n\n---\n\n".join(
            f"[{chunk['title']} — chunk {chunk['chunk_index']}]\n{chunk['content']}"
            for chunk in chunks
        )

    async def query(
        self,
        question: str,
        context: Optional[str] = None,
        temperature: float = 0.7,
        max_tokens: int = 2000
    ) -> Dict[str, Any]:
        """Exécute le pipeline RAG : embedding OVH → recherche pgvector → génération LLM OVH.

        Les appels bloquants (client OpenAI synchrone, psycopg2) sont déportés
        hors de la boucle événementielle via asyncio.to_thread. Les erreurs sont
        journalisées (logger.error) puis relancées avec un message français ne
        divulguant aucun secret.
        """
        start_time = time.time()

        # Garde de token : refuser tôt si une clé requise est absente (Req 5.3).
        if not self.embed_token:
            raise Exception(
                "Configuration manquante : OVH_AI_TOKEN est requis pour l'embedding OPCP Companion."
            )
        if not self.llm_token:
            raise Exception(
                "Configuration manquante : LLM_TOKEN (ou OVH_AI_TOKEN de repli) est requis pour la génération OPCP Companion."
            )

        logger.info(
            f"[GenAI] -> OPCP Companion pipeline start "
            f"embed_model={self.embedding_model} llm_model={self.llm_model} "
            f"top_k={self.top_k} question=\"{_preview(question)}\""
        )

        # 1. Embedding de la question (appel OVH) — Req 5.2
        try:
            embed_client = self._get_embed_client()
            query_vector = await asyncio.to_thread(
                self._embed_query, embed_client, question
            )
        except Exception as e:
            logger.error(f"OPCP Companion embedding failed: {str(e)}")
            raise Exception(
                f"Échec de l'appel OVH (embedding) : impossible de calculer le vecteur de la question ({str(e)})"
            )

        # 2. Récupération des fragments dans pgvector — Req 5.1
        # La connexion est empruntée au pool partagé (ouvert une seule fois) puis
        # restituée dans le bloc finally, au lieu d'ouvrir/fermer une connexion
        # psycopg2 à chaque requête.
        conn = None
        conn_broken = False
        try:
            conn = await asyncio.to_thread(self._get_pg_connection)
            # Provisionnement idempotent du magasin vectoriel, exécuté AU PLUS UNE
            # FOIS par processus (hors du chemin critique des requêtes
            # suivantes). Au premier appel, le DDL « CREATE EXTENSION/TABLE IF NOT
            # EXISTS » est émis sur la connexion de recherche AVANT le SELECT ;
            # les appels suivants sont des no-op. En cas d'échec, on lève un
            # message clair nommant la table cible et la base vectorielle, sans
            # divulguer PG_PASSWORD. Req 2.1-2.3
            try:
                if not _is_vector_store_provisioned():
                    await asyncio.to_thread(self.ensure_vector_store, conn)
                    _mark_vector_store_provisioned()
            except Exception as provisioning_error:
                conn_broken = True
                logger.error(
                    f"OPCP Companion vector store provisioning failed: {str(provisioning_error)}"
                )
                raise Exception(
                    f"Impossible de provisionner la table « {self.table_name} » "
                    f"dans la base de données vectorielle "
                    f"« {settings.PG_DB} » sur {settings.PG_HOST}:{settings.PG_PORT} "
                    f"({str(provisioning_error)})"
                )
            chunks = await asyncio.to_thread(
                self._search, conn, query_vector, self.top_k
            )
        except Exception as e:
            conn_broken = True
            logger.error(f"OPCP Companion pgvector search failed: {str(e)}")
            raise Exception(
                f"Échec de la connexion ou de la recherche dans la base de données vectorielle ({str(e)})"
            )
        finally:
            if conn is not None:
                try:
                    await asyncio.to_thread(
                        self._release_pg_connection, conn, conn_broken
                    )
                except Exception:  # pragma: no cover - defensive
                    pass

        # 3. Assemblage du contexte et génération de la réponse (appel OVH) — Req 5.2
        context_str = self._build_context(chunks)
        logger.info(
            f"[GenAI] OPCP Companion retrieved {len(chunks)} chunk(s): "
            + ", ".join(
                f"{c['title']}#{c['chunk_index']}({c['similarity']})" for c in chunks
            )
        )
        _log_genai_request(
            "opcp_companion", self.llm_model, self.llm_endpoint, question,
            len(context_str) + len(question), temperature, max_tokens,
        )
        try:
            llm_client = self._get_llm_client()
            response = await asyncio.to_thread(
                lambda: llm_client.responses.create(
                    model=self.llm_model,
                    instructions=SYSTEM_PROMPT.format(context=context_str),
                    input=question,
                    store=False,
                    max_output_tokens=max_tokens,
                    temperature=temperature,
                )
            )
        except Exception as e:
            logger.error(f"OPCP Companion generation failed: {str(e)}")
            raise Exception(
                f"Échec de l'appel OVH (génération) : impossible de produire la réponse ({str(e)})"
            )

        answer = response.output_text.strip()

        # tokens_used depuis l'usage rapporté, sinon approximation par mots.
        tokens_used = len(answer.split())
        usage = getattr(response, "usage", None)
        if usage is not None:
            total = getattr(usage, "total_tokens", None)
            if total is not None:
                tokens_used = total

        processing_time = max(0.0, time.time() - start_time)
        _log_genai_response(
            "opcp_companion", self.llm_model, processing_time, answer, tokens_used
        )

        return {
            "answer": answer,
            "processing_time": processing_time,
            "tokens_used": tokens_used,
            "provider": "opcp_companion",
            "model": self.llm_model,
            "sources": self._chunks_to_sources(chunks),
        }


def get_ai_provider(provider_name: str) -> AIProvider:
    """Factory function to get AI provider instance"""
    providers = {
        "kiro": KiroAIProvider,
        "claude": ClaudeAIProvider,
        "shai": ShaiAIProvider,
        "openai": OpenAIProvider,
        "opcp_companion": OpcpCompanionProvider
    }
    
    provider_class = providers.get(provider_name)
    if not provider_class:
        raise ValueError(f"Unknown AI provider: {provider_name}")
    
    return provider_class()
