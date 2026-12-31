# Changelog

What each release of ai-flow changes for the people who comment its
commands and the repos that call its workflows, newest first;
*Unreleased* is what the next release will carry. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the
versions [Semantic Versioning](https://semver.org/spec/v2.0.0.html);
the current version is in `VERSION`.

## [Unreleased]

### Changed

- `/build` on an issue builds nothing: it answers with the one line
  naming the assignment that drives the plan — `assign @d3mlabs-buildhost
  to drive this plan` — in place on the command comment, and makes no
  other write (no `dev plan build`, no dispatch, no `held` label lifted,
  no comment posted). A plan is driven by the identity it is assigned to
  ([plans#139](https://github.com/d3mlabs/plans/issues/139#decision-build-leaves-the-issue-surface)),
  and assigning the org's build user is the act that hands it to the
  org's relays, available in the web UI, `gh` and `dev plan open`.
  `/build --split`, `--model`, an instruction and a quote all get the
  same answer. `/build` on a pull request is unchanged.
