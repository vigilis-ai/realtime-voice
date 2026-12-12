# Security

## Reporting a vulnerability

Please report it privately through GitHub: the **Security** tab of this repository, then
**Report a vulnerability**. Don't open a public issue for it.

## What the build checks

Every push, every pull request and every Monday, `.github/workflows/security.yml` checks each
npm and Gradle package the kit uses against the OSV vulnerability database, and the git history
for secrets. On pull requests, GitHub's dependency review also checks the Swift package. A
finding fails the build until the package is upgraded or the finding is accepted, with a reason
and an end date, in `osv-scanner.toml`.

Every finding also gets a GitHub issue: label `dependency-vulnerability` for packages,
`secret-in-history` for secrets (rule, file and commit only, never the value). The scanners and
their logs are public, so the issues add a dated history rather than new information. An issue
closes when the package is upgraded, the finding is accepted in `osv-scanner.toml`, or a rotated
secret's fingerprint is added to `.gitleaksignore`, and reopens if the finding comes back.

A vulnerability you find by hand, that the scans don't catch, goes through private reporting
above. It is published as a security advisory once it is fixed.
