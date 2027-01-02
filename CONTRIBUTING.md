# Contributing

Bug reports are welcome as [issues](https://github.com/codebutler/AfterTalk/issues). Please say which
Mac, system version and connection you use, and what `aft --log-level debug` prints if you can. Logs
can contain names and addresses from your network, so look through them first.

## Build and test

You need Swift 6.4 or later, on macOS 15 or later or on Linux.

```sh
swift build --product aft
swift test --filter AFPSessionTests   # one test target
swift test                            # everything
```

[Building AfterTalk](docs/BUILDING.md) has the steps for installing Swift on Linux. The
[contributing guide](https://codebutler.github.io/AfterTalk/docs/contributing/) shows where each part
of the code is, and how to build the macOS app, the Linux app and the website.

## Send a change

- Use a [Conventional Commits](https://www.conventionalcommits.org/) title for the pull request, such
  as `fix(afp): handle empty resource fork reads`.
- Put protocol and file format code in a library in `Sources/`, so that the app, `aft` and the MCP
  server can share it.
- When you change what goes over the network, name the specification or the page in
  [`docs/reverse-engineering/`](docs/reverse-engineering/) that it follows, and try it with a real or
  emulated Mac. [VM Lab Setup](docs/testing/VM_LAB_SETUP.md) explains how to run one.
- Add a test that fails without your fix.
- Show before and after pictures of anything that looks different.

[AGENTS.md](AGENTS.md) has the full rules for coding agents.
