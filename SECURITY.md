# Security policy

Meridian has **not been audited**. It is published as a reference implementation and portfolio project, and should
not be used to hold real funds.

## Reporting a vulnerability

Please report suspected vulnerabilities privately through GitHub's
[private vulnerability reporting](https://github.com/hridambasu/meridian-evm/security/advisories/new) rather than in a
public issue. Include a description of the issue, the affected contract and function, and a proof of concept (a Foundry
test is ideal).

You can expect an acknowledgement within a few days. Confirmed issues will be fixed in the repository and credited to
the reporter unless they prefer otherwise.

## Scope

In scope: everything under `src/`, excluding `src/mocks/`, which exists only for tests and the local demo.

Out of scope: the keeper bots and dashboard (local-devnet tooling that ships with well-known Anvil test keys), and
issues that depend on a malicious market creator's own choice of oracle or collateral token, since markets are
isolated by design.
