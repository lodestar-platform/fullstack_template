# Changing the template itself

Read this with [`AGENTS.md`](../AGENTS.md) when the change is to the template, not to one project made from it. Don't
adopt: the placeholder name and domain stay. [`CONTRIBUTING.md`](../CONTRIBUTING.md) is the workflow.

- **Write for every adopter.** No real name, host or repository of anyone who uses it.
- **The changelog entry says "When adopting":** what a project must do when it takes the change, or that there is
  nothing to do ([Releasing](../wiki/releasing.md)).
- **A frozen script** ([rule 6](../AGENTS.md#mandatory-rules-each-with-a-why)) has its blob id pinned in
  `tests/supply_chain/test_vex_statements.py`: change the script and the id together.
- **Some things are not changed here:**

| What | Repository |
|---|---|
| The shared CI: most of what `ci.yml` and `release.yml` run ([The shared CI](../wiki/ci-cd.md#the-shared-ci)) | `pipelines` |
| The signed charts `app-lib`, `tenant` and `secret-store` ([The chart from the library](../wiki/infrastructure.md#the-chart-from-the-library)) | `charts` |

A change there is released there first; this repository then takes the new version.
