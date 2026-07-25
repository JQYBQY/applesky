# OAuth roadmap

artsky (the web app) signs in with AT Protocol OAuth via `@atproto/oauth-client-browser`.
AppleSky currently uses **app passwords** (`com.atproto.server.createSession`), stored only as
tokens in the Keychain. This is the standard approach for native AT Protocol clients today and
requires no server.

## Why not OAuth yet

AT Protocol OAuth for a native app requires:

1. **Hosted client metadata** — a public HTTPS JSON document (`client_metadata.json`) whose URL is
   the app's `client_id`. It must live on a domain the app owner controls (e.g. the artsky GitHub
   Pages site) and declare the app's redirect URIs (custom scheme or universal link).
2. **DPoP** (proof-of-possession) on every token request — ES256 keypair generation and per-request
   JWT signing.
3. **PAR** (pushed authorization requests) + PKCE against the user's PDS authorization server.
4. An in-app browser flow (`ASWebAuthenticationSession`).

All of this is implementable with no dependencies (CryptoKit covers ES256), but it needs the hosted
metadata file published under the project's domain before it can work at all.

## Plan

- [ ] Publish `https://<domain>/applesky/client-metadata.json` (can piggyback on the artsky
      GitHub Pages deployment).
- [ ] `OAuthSession` implementation: PAR → auth code (ASWebAuthenticationSession) → DPoP-bound
      tokens; refresh with DPoP nonce retry.
- [ ] Keep `SessionStore` protocol-compatible so accounts created via app password and OAuth
      coexist; migrate opportunistically.
