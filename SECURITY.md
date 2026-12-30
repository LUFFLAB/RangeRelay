# Security policy

## Supported versions

Security fixes go into the latest release. Update to it before you report a problem.

## Report a vulnerability

[Report it privately on GitHub](https://github.com/LUFFLAB/RangeRelay/security/advisories/new). Do not open a public issue or pull request.

Include the RangeRelay version, the OS version and the steps to reproduce the problem. These are examples of security problems:

- A server can make RangeRelay write outside the partial download or the destination.
- RangeRelay combines bytes from two different files and reports success.
- A credential from a request ends up in a checkpoint or in the app's cache.

You can follow the report and the fix in the same private thread. The published advisory credits you unless you ask to stay anonymous.
