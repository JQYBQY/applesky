# OAuth (implemented)

AppleSky uses **AT Protocol OAuth** for all sign-ins, including remembered accounts.
A remembered account supplies its DID for discovery. Existing bearer sessions can still
refresh until the server requires sign-in again. Registration remains separate.

## Security model

- The user's password is only ever typed into their PDS's own login page inside an
  `ASWebAuthenticationSession` browser sheet — never into the app.
- **PKCE (S256)** + `state` + issuer check protect the authorization code.
- **PAR**: the authorization request is pushed server-side first; the browser URL carries only a
  `request_uri`.
- **DPoP (RFC 9449)**: tokens are bound to a P-256 key generated on-device per account. Every
  request carries a fresh proof JWT (with `ath` token hash and server nonce); a stolen token is
  useless without the key. Keychain stores the key and tokens. A separate file-protected recovery copy also contains them. See the [storage review](ATPROTO-REVIEW.md).
- After token exchange the app verifies the returned `sub` DID: its PDS's advertised authorization
  server must equal the issuer we authenticated with (blocks cross-server token substitution).
- No client secret exists — this is a public client; the identity anchor is the hosted metadata URL.

## Client metadata

`client_id` = `https://jqybqy.github.io/applesky/client-metadata.json`, served by GitHub Pages
from this repo's `docs/` folder ([docs/client-metadata.json](client-metadata.json)). The redirect
URI uses the spec-required reverse-domain custom scheme: `io.github.jqybqy:/oauth/callback`.

**If you fork/rehost:** change `clientId`/`redirectURI` in `ATOAuth.Config.production`
(`AppleSky/Core/ATProto/OAuth.swift`) and republish the JSON on your own domain — the scheme must
be your host in reverse-domain order. Existing OAuth accounts must sign in again after the client ID changes.

## Flow (all in `Core/ATProto/OAuth.swift`, no dependencies)

1. Resolve handle → DID (AppView) → PDS (plc.directory / did:web).
2. `GET {pds}/.well-known/oauth-protected-resource` → authorization server;
   `GET {as}/.well-known/oauth-authorization-server` → endpoints (issuer host must match).
3. Generate P-256 DPoP key, PKCE verifier, state; `POST` PAR (DPoP-signed, `use_dpop_nonce`
   retry) with `login_hint`.
4. Open `authorization_endpoint?client_id&request_uri` in the browser sheet.
5. Callback `io.github.jqybqy:/oauth/callback?code&state&iss` → verify state + iss.
6. Token exchange (DPoP + `code_verifier`) → DPoP-bound access/refresh tokens + `sub`.
7. Verify `sub`'s PDS ↔ issuer binding; store account in Keychain.
8. XRPC transport sends `Authorization: DPoP <token>` + per-request proof with nonce rotation;
   refresh uses `grant_type=refresh_token` with the same key.

Scope: `atproto transition:generic transition:chat.bsky` (chat needs its own transition scope).

## Tests

`AppleSkyTests/OAuthTests.swift`: RFC 7636 PKCE vector, DPoP proof structure + real signature
verification, per-origin nonce tracking, Keychain model round-trip (incl. legacy app-password
records).
