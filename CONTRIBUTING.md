# Contributing to LocalAgent

Anyone can open an [issue](https://github.com/dharllc/LocalAgent/issues) or propose a change. Use [Discussions](https://github.com/dharllc/LocalAgent/discussions) for questions and early ideas. Please [report security issues privately](SECURITY.md).

For bug reports, include the app version, macOS version, Mac chip, model identifier if relevant, and steps to reproduce with invented data. Keep raw traces, private files and conversations out of public reports.

## Propose a change

1. Fork [LocalAgent](https://github.com/dharllc/LocalAgent) and create a branch from `main`.
2. Read the [overview](docs/spec/overview.md) and the relevant [specification](docs/README.md). Keep the change focused. Add tests and update the specification when behavior changes.
3. Run `make doctor`, then `make test` on an Apple Silicon Mac. Use `make lint` for formatting and type checks. It can reformat Swift files, so review the diff.
4. Open a pull request against `main`. Describe the problem, the change and the checks you ran. Mention any checks you could not run. For interface changes, include light and dark screenshots with sample data.

Keep model weights, build output, credentials and personal data out of your branch. Leave `VERSION`, `CHANGELOG.md` and release numbering to the maintainer. The [engineering rules](AGENTS.md) describe how the app is built and tested.

## Review and releases

Every change requires approval from [@dharllc](https://github.com/dharllc). If you push more changes after approval, the updated diff needs another review.

Development happens in a separate repository. The maintainer brings approved changes into that repository and publishes each release as a single snapshot. A contribution may therefore be closed with a link to its release instead of being merged directly here.
