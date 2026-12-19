"""Scrub credentials from text before it is shown, logged or stored.

The rules cover the Authorization scheme table (a
known scheme keeps its word, an unknown one loses the whole value), signed-URL
query signatures, provider key shapes (`sk-…`, `xox*-`, `vck_`, `AIza…`, JWT),
the passwords of the proxies this process would use (raw and percent-decoded),
plus long random-looking tokens — with support ids (`req_…`, `gen-…`) and
trace ids (`cf-ray`, "request id") kept so a user can quote them.
"""

from __future__ import annotations

import itertools
import os
import re

MARK = "***"
MAX_SCAN = 64 * 1024
_MIN_SECRET_LEN = 8
_SECRET_SUFFIXES = ("_API_KEY", "_KEY", "_TOKEN", "_SECRET")

#: Names added with `remember_env` (their values are read at redact time).
_extra_envs: set[str] = set()
#: Values remembered directly with `remember_value`.
_SECRET_VALUES: set[str] = set()

# Auth schemes beyond Bearer/Basic (compat gateways echo these back): after
# `Authorization:` the token is the word AFTER the scheme, not the scheme.
_AUTH_SCHEMES = (
    r"(?:Token|ApiKey|API-Key|OAuth|Digest|Negotiate|Hawk|Mutual|HOBA"
    r"|MAC|HMAC|AWS4-HMAC-SHA256|SCRAM-SHA-[0-9]+)"
)

_PATTERNS: list[tuple[re.Pattern[str], str]] = [
    # Authorization: Bearer <token>, Basic <token>
    (re.compile(r"\b(Bearer|Basic)\s+[A-Za-z0-9._~+/=\-]{6,}", re.I), r"\1 " + MARK),
    # Authorization: <scheme> <token> — keep the scheme word, scrub the token.
    (
        re.compile(
            r"(authorization\"?\s*[:=]\s*\"?" + _AUTH_SCHEMES + r"\s+)[^\s\"',;&}]{6,}", re.I
        ),
        r"\1" + MARK,
    ),
    # Authorization: a scheme not listed above — nothing of the value survives.
    (
        re.compile(
            r"(authorization\"?\s*[:=]\s*\"?)"
            r"(?!\s*(?:(?:Bearer|Basic)|" + _AUTH_SCHEMES + r")\b)[^\r\n\"']+",
            re.I,
        ),
        r"\1" + MARK,
    ),
    # ?key=… &api_key=… &access_token=…, and signed-URL signatures
    # (?sig=… Azure SAS, X-Amz-Signature / X-Goog-Signature).
    (
        re.compile(
            r"([?&;](?:key|api[_-]?key|apikey|access[_-]?token|token|secret|sig|signature"
            r"|x-amz-signature|x-amz-security-token|x-amz-credential|x-goog-signature"
            r"|x-goog-credential)=)[^&\s\"'<>]+",
            re.I,
        ),
        r"\1" + MARK,
    ),
    # api-key: ***  x-api-key=…  "api_key": "…"
    (
        re.compile(
            r"((?:x-goog-api-key|x-api-key|api[_-]?key|access[_-]?token|authorization)"
            r"\"?\s*[:=]\s*\"?)(?!Bearer\b|Basic\b|" + _AUTH_SCHEMES + r"\b)[^\s\"',;&}]{6,}",
            re.I,
        ),
        r"\1" + MARK,
    ),
    # Signature=… outside a query (AWS SigV4), Azure connection-string secrets.
    (
        re.compile(
            r"(\b(?:signature|accountkey|sharedaccesskey|sharedaccesssignature)"
            r"\"?\s*=\s*\"?)[^\s\"',;&}]{6,}",
            re.I,
        ),
        r"\1" + MARK,
    ),
    # OpenAI, OpenRouter, Anthropic, DashScope style.
    (re.compile(r"\bsk-[A-Za-z0-9_\-]{8,}"), MARK),
    # GitHub tokens.
    (re.compile(r"\bgh[pousr]_[A-Za-z0-9]{20,}"), MARK),
    # Slack tokens: xoxb-, xoxp-, xoxa-, xoxo-, xoxs-, xoxr-
    (re.compile(r"\bxox[abposr]-[A-Za-z0-9\-]{8,}"), MARK),
    # Vercel AI Gateway keys.
    (re.compile(r"\bvck_[A-Za-z0-9_\-]{16,}"), MARK),
    # Google API keys.
    (re.compile(r"\bAIza[0-9A-Za-z_\-]{30,}"), MARK),
    # JWTs: three base64url segments with a {"alg"…} header (eyJ…).
    (re.compile(r"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}"), MARK),
    # api_key=…, token=…, secret=…, password=… (the label goes with the value).
    (re.compile(r"(?i)(?<![\w-])(api[_-]?key|token|secret|password)\s*[=:]\s*\S+"), MARK),
]

#: A whitespace-free token that may carry `user:password@` in a URL.
_URL_TOKEN = re.compile(r"\S+://\S*@\S*")


def remember_env(name: str) -> None:
    """Treat env var `name` as holding a secret from now on."""
    if name:
        _extra_envs.add(name)
        remember_value(os.environ.get(name, ""))


def remember_value(value: str) -> None:
    """Remember one secret value (a key read from a config file)."""
    if len(value) >= _MIN_SECRET_LEN:
        _SECRET_VALUES.add(value)


def _secret_env_names() -> set[str]:
    names = set(_extra_envs)
    names |= {k for k in os.environ if k.upper().endswith(_SECRET_SUFFIXES)}
    return names


def configured_secrets() -> list[str]:
    """Values of every key env var that is set, longest first."""
    values = {os.environ.get(name, "") for name in _secret_env_names()} | _SECRET_VALUES
    return sorted((v for v in values if len(v) >= _MIN_SECRET_LEN), key=len, reverse=True)


def proxy_passwords() -> list[str]:
    """Passwords in the proxies this process would use (`*_PROXY` env vars,
    else the macOS system setting), raw and percent-decoded."""
    import urllib.request
    from urllib.parse import unquote, urlsplit

    try:
        proxies = urllib.request.getproxies()
    except Exception:
        return []
    out: set[str] = set()
    for url in proxies.values():
        try:
            password = urlsplit(url if "://" in url else f"//{url}").password
        except ValueError:
            continue
        if password:
            out |= {password, unquote(password)}
    return sorted(out)


def _scrub_url(match: re.Match[str]) -> str:
    """`user:password@` in a URL → `***@`; the host and path stay readable."""
    token = match.group(0)
    start = token.find("://")
    at = token.rfind("@")
    if start < 0 or at < start + 3:
        return token
    return token[:start] + "://" + MARK + token[at:]


# A run of key characters (or one with a "****" mask: a server echoing part of
# a key). "+", "/" and "=" belong to the run so a base64 secret is scrubbed
# whole, not in pieces around each "/".
_KEYISH_RUN = re.compile(r"(?<![A-Za-z0-9_\-*+/=])[A-Za-z0-9_\-*+/=]{12,}(?![A-Za-z0-9_\-*+/=])")
_LONG_PIECE = 16  # a key's random part; model ids, UUIDs and dates split shorter
_BASE64_MIN = 20  # alphanumerics in a base64 secret

# Ids a user quotes to a provider's support: never secrets, always kept.
_SUPPORT_ID = re.compile(r"(?:req_|gen-)[A-Za-z0-9]", re.I)
_ID_LABEL = re.compile(
    r"\b(?:request[\s_-]?id|cf[\s_-]?ray|trace[\s_-]?id|trace|correlation[\s_-]?id)"
    r"[\"']?\s*(?:[:=]|is)?\s*[\"'`(]?\s*$",
    re.I,
)


def _looks_random(piece: str) -> bool:
    """A piece of a token that looks like the random part of a key: long,
    letters and digits mixed, many distinct characters."""
    if len(piece) < _LONG_PIECE:
        return False
    digits = sum(c.isdigit() for c in piece)
    letters = sum(c.isalpha() for c in piece)
    return digits >= 2 and letters >= 2 and len(set(piece)) >= 10


def _looks_base64(run: str) -> bool:
    """A run with "+", "/" or "=" that reads as one base64 secret."""
    compact = "".join(c for c in run if c.isalnum())
    if len(compact) < _BASE64_MIN or not _looks_random(compact):
        return False
    kinds = ["d" if c.isdigit() else "u" if c.isupper() else "l" for c in compact]
    switches = sum(a != b for a, b in itertools.pairwise(kinds))
    return switches >= 0.3 * len(compact)


def _is_support_id(match: re.Match[str]) -> bool:
    run = match.group(0)
    if _SUPPORT_ID.match(run):
        return True
    before = match.string[max(0, match.start() - 40) : match.start()]
    return bool(_ID_LABEL.search(before))


def _scrub_keyish(match: re.Match[str]) -> str:
    run = match.group(0)
    if _is_support_id(match):
        return run
    if "****" in run and re.search(r"[A-Za-z0-9]", run):
        return MARK  # a masked key: what is left of it still identifies it
    if any(_looks_random(p) for p in re.split(r"[-_*+/=]", run)):
        return MARK
    if any(c in run for c in "+/=") and _looks_base64(run):
        return MARK
    return run


def scrub_long_tokens(text: str) -> str:
    """Key-like tokens of no known shape scrubbed; support/trace ids kept."""
    if not text:
        return text
    return _KEYISH_RUN.sub(_scrub_keyish, text[:MAX_SCAN])


def redact(text: str, extra: tuple[str, ...] | list[str] = ()) -> str:
    """`text` with configured key values, the proxies' passwords, `extra`
    values, URL credentials and token shapes scrubbed."""
    if not text:
        return text
    text = text[:MAX_SCAN]
    candidates = (*proxy_passwords(), *extra)
    values = sorted(
        {*configured_secrets(), *(v for v in candidates if v and len(v) >= _MIN_SECRET_LEN)},
        key=len,
        reverse=True,
    )
    for value in values:
        if value in text:
            text = text.replace(value, MARK)
    if "://" in text:
        text = _URL_TOKEN.sub(_scrub_url, text)
    for pattern, repl in _PATTERNS:
        text = pattern.sub(repl, text)
    return text


def scrub(text: str) -> str:
    """`redact` then `scrub_long_tokens` — anything that looks like a credential."""
    return scrub_long_tokens(redact(text))


def redact_provider_text(text: str, extra: tuple[str, ...] | list[str] = ()) -> str:
    """`redact`, then `scrub_long_tokens`: for a provider's error message."""
    return scrub_long_tokens(redact(text, extra))


def error_text(exc: BaseException, limit: int = 300) -> str:
    """`str(exc)` scrubbed and cut to `limit` characters."""
    return redact_provider_text(str(exc))[:limit]
