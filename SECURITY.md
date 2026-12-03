# Security policy

This repository holds the compose files of the runner's public stacks:
Forgejo's runner, which runs CI jobs with the host's Docker. A weakness in
them can let someone run code on the runner, or take its jobs and the
secrets they carry.

## Reporting a vulnerability

Please report privately, through GitHub: the repository's **Security** tab,
then **Report a vulnerability**. Do not open a public issue or pull request for
a security problem.

Useful details: the stack and setting concerned, what an attacker can do, and
how to reproduce it against a stack started from this repository.

## Scope

- In scope: the compose files, the runner's configuration and CI in this
  repository.
- Out of scope: vulnerabilities in Forgejo's runner or in the jobs' image
  (report those to [Forgejo](https://code.forgejo.org/forgejo/runner) and
  [catthehacker](https://github.com/catthehacker/docker_images)). Updates to
  both arrive here through Renovate.
