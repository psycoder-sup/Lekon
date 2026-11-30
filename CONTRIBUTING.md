# Contributing to Lekon

Thanks for helping. Bug reports, small fixes and focused features are welcome. For a larger change, open an issue first so we can agree on the approach before you write it.

## Before you start

- Read [docs/MVP.md](docs/MVP.md) for the scope and [docs/DECISIONS.md](docs/DECISIONS.md) for the decisions behind it. A change that crosses those boundaries (accounts, sync, a remote MCP transport) needs an issue first.
- The MCP tools follow [docs/MCP_CONTRACT.md](docs/MCP_CONTRACT.md). Change the contract and the code together.
- [AGENT.md](AGENT.md) lists every build and test command and the repository layout. It is written for coding agents and works as well for people.

## Build and test

```sh
swift build --scratch-path /tmp/lekon-build
swift test --scratch-path /tmp/lekon-build
python3 scripts/mcp_smoke.py /tmp/lekon-build/debug/LekonMCP
./scripts/build-app.sh && open build/Lekon.app
```

The development app is signed ad hoc and needs no Apple developer account. It keeps its own data in `~/Library/Application Support/Lekon`, apart from the released app.

## Pull requests

- Keep a pull request to one change, and match the surrounding code: naming, comments and error handling come from the neighbouring file.
- Add or update tests for behavior you change.
- Fill in every section of the [pull request template](.github/pull_request_template.md).
- [REVIEW.md](REVIEW.md) says what reviewers look for.
- Do not add a dependency without saying why in the commit message.

## Security

Do not open a public issue for a security problem. Use GitHub's private vulnerability reporting on this repository instead.

## License

By contributing, you agree that your contributions are licensed under the [MIT License](LICENSE).
