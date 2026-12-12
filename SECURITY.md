# Security policy

## Reporting a vulnerability

Please report security issues **privately** through GitHub Security Advisories
("Security" tab -> "Report a vulnerability") and do not open a public issue.
Include a description, affected version or commit, and a minimal reproduction if you have one.

Reports are handled on a best-effort basis by a single maintainer.

## No warranty

This software is provided under the MIT License **without any SLA, warranty, or guarantee of fitness for any
purpose**, including security. Fixes and disclosure timelines are not guaranteed. See `LICENSE`.

## Deployment

Do not expose this server directly to the public internet. It speaks HTTP/1.1 only, has no TLS, and uses a bounded
worker pool that slow clients can occupy. Run it behind a reverse proxy such as Caddy or Nginx.
