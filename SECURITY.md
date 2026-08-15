# Security Policy

dsh-remote is the security boundary that puts DeepSeek Harness on the internet. If you find a
security issue, **do not** open a public issue — report it through GitHub private security
advisories (the repository's **Security** tab → **Report a vulnerability**). We triage and respond
as quickly as we can.

## Threat model

- **Assets** — the host's DSH session data, the host filesystem, and command execution.
- **Attack surface** — the public tunnel URL (HTTPS at the Cloudflare edge), the pairing endpoint,
  and the gateway itself.
- **Trust boundaries** — the pairing code is the one-time trust anchor (like the Paseo pairing QR);
  the session cookie is the long-term credential; DSH itself listens on loopback only and is never
  directly exposed.

## Security properties

1. **No inbound ports** — the host only makes outbound connections (cloudflared); nothing on the
   public internet can connect directly to any service.
2. **Pairing code** — 8 characters (ambiguous characters excluded), 10-minute expiry, single use,
   5-failure rate limit per IP. The real client IP is read from the `CF-Connecting-IP` header
   injected by the Cloudflare edge (the gateway is loopback-only, so the header is trustworthy).
3. **Sessions** — HMAC-SHA256 signed (256-bit random key, mode 600), 1-year validity,
   `HttpOnly + SameSite + Secure` (over the HTTPS tunnel), constant-time comparison.
4. **Revocable** — per-device revocation (`dsh-remote devices revoke`) and full revocation
   (`dsh-remote revoke`, bumps the session epoch).
5. **Auditing** — `audit.log` records pairing, revocation, rate limiting, and invalid sessions
   (sanitized — no pairing codes or cookie contents; records the real client IP; rotated weekly,
   12 copies kept).
6. **Host rewriting** — the gateway forces the Host header back to loopback, reusing DSH's own
   DNS-rebinding trust fence (this is also what makes remote clients able to use privileged
   methods).
7. **Least privilege** — the gateway runs as the same non-root service user as dsh-web (except on
   direct-root installs); key/device/audit state files share that ownership with 600/700 modes.

## Known limitations (honest boundaries)

- Tunnel traffic is relayed by Cloudflare, whose edge can technically see decrypted traffic — true
  of every public tunnel service. For sensitive code, use a named tunnel + Cloudflare Access, or a
  self-hosted relay (frp; see docs/operations.md).
- A quick-tunnel URL changes after a host reboot (or any tunnel restart) — run
  `sudo dsh-remote pair` again. Named tunnels are unaffected.
- In remote scenarios, DSH hides a few "open file on this machine" buttons (official loopback
  design); see docs/operations.md.
- `dsh-remote self-update` validates the new script only shallowly (first line + a marker string) —
  only feed it an install.sh you trust.

## Reporting scope

- **In scope** — gateway authentication/pairing/rate-limit bypasses, audit gaps, and credential
  exposure issues.
- **Out of scope** — known issues in upstream dependencies (Cloudflare, DSH itself) and pure
  denial-of-service of a quick tunnel (no resource guarantees).
