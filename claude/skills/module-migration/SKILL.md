---
name: module-migration
description: Walk an operator through the one-time migration of a subspace environment's terraform onto a module vendored by subspace (modules/<template> with a module.yml), including forked or hand-modified modules. Use when `subspace upgrade` prints this file's path.
---

# Module migration

`subspace upgrade` works on an environment whose terraform uses a module subspace vendored:
`config/subspace/terraform/<env>/modules/<template>/` with a `module.yml`.  This skill moves one
environment there, once, with the operator.  Templates: `oxenwagen` (load-balanced web servers
and workers) and `workhorse` (one server).

The subspace gem is three directories above this file:

- `terraform/modules/<template>/` — the version `subspace upgrade <env> --revendor` installs.
- `terraform/module_history/<template>/` — every version subspace has bundled: `versions.yml`
  maps each version to its files' sha256s, and `files/<sha256>` holds their content.

`main.tf` below means the environment's `config/subspace/terraform/<env>/main.tf`.  The module
has its own `main.tf`, always called the module's `main.tf`.

## Rules

- Never run `terraform apply`, `terraform state mv`, `git commit`, or anything else that
  changes AWS, terraform state or git history.  The operator runs those and pastes the output
  back to you.
- The operator also runs every oxenwagen `subspace upgrade <env> --migrate`: it can apply.
- You run the commands that change none of those: `terraform init`, `terraform plan`, and
  `subspace upgrade <env> --revendor`, `--own`, `--status`, and workhorse's `--migrate` (it
  only prints the migration steps).
- Run `subspace upgrade` from the project root, and `terraform` in the environment directory,
  `config/subspace/terraform/<env>/`.
- Move and delete files in the project with `git mv` and `git rm`, so the operator's commit
  shows them.
- At every **Stop**, wait for the operator before going on.
- Decide each customization with the operator, one file at a time.  Change no file before the
  operator confirms its decision.
- Read files as you need them, not the whole project up front.

## Step 1 — Inventory

Ask which environment, if you weren't told.  Read its `main.tf` and list its directory.
Classify the module source:

- a local fork (e.g. `./module_source`, `./module_source/production`, `./oxenwagen`)
- a git URL, with or without `?ref=` (the deployed copy is the one in `.terraform/modules/`)
- an absolute path to a local checkout
- `modules/<template>` whose `module.yml` has `repo:`/`ref:` instead of `files:`: a copy
  subspace didn't vendor.  Treat it as a local fork already at `modules/<template>`.
- `modules/<template>` whose `module.yml` has `files:` or `checksums:`: already vendored by
  subspace.  Skip to Step 7 if `main.tf` is still on count-based variables (oxenwagen
  `web_instance_count`, workhorse `instance_ami`), otherwise to Step 9.  Step 8 re-vendors it
  in place.
- no module, the resources flat in the environment directory: this skill doesn't cover it.
  Tell the operator it needs its own plan, and stop.

Read `git log -p -- main.tf` for where the module source came from: a commit that replaced a
`terraform-subspace-<template>` git URL with a local copy names the ref the fork was copied
from.  Note resources named differently from the template's (e.g. `aws_instance.web_24_04`,
`aws_instance.worker_numbat`), and files in the module directory the template doesn't have.

Run `terraform init` if `.terraform/` is missing, then `terraform plan`.  It must show no
changes: every later plan is read as the migration's own changes.  If either fails because
the local Terraform doesn't meet a Terraform Cloud workspace's version requirement, stop: the
operator either raises the workspace's Terraform version (Settings → General; one-way for its
state) or installs the required version locally.

**Stop:** show the operator the classification.  If the plan shows changes, the operator
resolves them before going on.

## Step 2 — Closest version

Find the closest version of the template among upstream commits and subspace's bundled
versions.  Upstream is `git@github.com:tenforwardconsulting/terraform-subspace-<template>.git`.
Ask whether the operator has checkouts, and have them fetch first: a stale checkout gives a
wrong base without an error.  Otherwise clone into a temp directory, keeping the
`terraform-subspace-<template>` directory name (the scan reads the template from it).  Clone
both unless the module source, the module block's name or `main.tf`'s history names the
template.  Run:

    ruby <this directory>/scan.rb <upstream checkout>... -- <module directory>

It ranks every version by how many `.tf` lines differ from the module (whitespace ignored) and
prints the five nearest, marking commits only on a branch, never on upstream `main`.  For the
nearest it lists the files that differ, the files the template doesn't have, and the
template's files the module is missing, `.tf` or not.  If no file matches any version, say so
and ask the operator which template and version it came from.

The base is the ref Step 1 found the fork was copied from, if it's among the nearest.  Resolve
it to a commit first: a branch may have moved since the copy, so take the branch's commit at
the copy commit's date, `git rev-list -1 --before=<date> origin/<branch>`.
Otherwise it's the nearest, preferring a commit on `main` over a branch-only one at the same
count.  A wrong base makes Step 3 credit upstream changes to the project.

**Stop:** show the operator the candidates and the base you chose.

## Step 3 — Why each file diverged

For each file that differs from the base, each extra file and each missing file:

1. Diff it against the base.
2. Read the project's history of it: `git log --follow -p -- <file>`.  A copy in `.terraform/`
   has no project history.
3. Summarise what differs and the reason the commits give.  If there is no history, or it is
   one bulk copy, say there is no recorded reason and show the diff; don't guess one.

## Step 4 — Decide, one file at a time

For each file, recommend one of:

- **revert** to subspace's version — the default when there's no recorded reason, or when
  subspace's version now covers it.  A project value the revert drops (e.g. a variable
  default changed to `web_volume_size = 32`) becomes a module argument in `main.tf`.
- **own** — the project needs it and it belongs in the module (e.g. a valkey `redis.tf`).
  Subspace keeps an owned file as is and shows later upstream changes to it as a diff.  Show:
  - what changed in this file between the base and subspace's version: owning keeps the
    project's copy, so those changes are only picked up if folded in now;
  - every variable, local, resource and output it references or provides, checked against
    subspace's other files, which stay managed (e.g. subspace's `web.tf` uses
    `local.subnet_ids` from `vpc.tf`; its `variables.tf` declares `redis_node_count`).  Step 5
    brings the owned file onto those names.
- **move to root** — a resource the project adds that doesn't need the module's internals:
  it moves into the environment's own `.tf` files with a `moved` block.
- **propose upstream** — a fix every project should get: the operator raises it against
  subspace; own it until it ships.

A file the module is missing (e.g. `README.md`, `doc/`) is taken back by default:
`--revendor` installs it.  To keep it out, own it with no file (Step 8).

Present each with your recommendation and wait for the operator's decision.

**Stop:** list every decision.

## Step 5 — Converge to subspace's version, minus slots

Edit the existing module source so that it matches subspace's version except for the
count → slot conversion: diff the base against subspace's version and apply everything but
the slot changes.  The count-era variables, and anything the count-based files still use, stay
until Step 8; everything else goes in here, including locals and outputs the slot files will
use.

- Reverted files take these changes in full; owned files take the ones folded in at Step 4,
  and are brought onto the names and outputs subspace's managed files use.
- Project values a revert drops go into `main.tf` as module arguments.
- Moved-to-root resources go into the environment's `.tf` files with `moved` blocks.
- Renamed resources go back to the template's names, with `moved` blocks.

A git URL source can't be edited.  If it needs no change, leave it.  Otherwise copy it from
`.terraform/modules/` into `modules/<template>`, point `main.tf`'s source at
`./modules/<template>`, and edit the copy.

Run `terraform init -upgrade` (provider constraints may have changed), then `terraform plan`.
Explain every change it shows.

**Stop:** if the plan shows no changes, go on.  Otherwise the operator reviews the plan and
applies it as its own change, output-only changes included: Step 7's `--migrate` refuses any
non-empty plan.

## Step 6 — Into place

Skip this step if `main.tf` sources `./modules/<template>` or a `terraform-subspace-<template>`
git URL.  Otherwise `git mv` the module source to `modules/<template>` and point `main.tf`'s
source at `./modules/<template>` (keep the module block's name, so no state moves).  Run
`terraform init`; the plan must show no changes.

## Step 7 — Convert to slots

- **oxenwagen:** the operator runs `subspace upgrade <env> --migrate` and pastes its output.  It
  checks the plan is clean, then prints slot maps, root outputs and `moved` blocks read from
  live state.  Make the edits it prints in `main.tf`.
- **workhorse:** run `subspace upgrade <env> --migrate`, which prints the migration steps, and
  make their `main.tf` edits (`instances` map, `active_instance`, root outputs).  Their values
  are examples: take the real ones from `main.tf`'s current arguments and the live
  `aws_instance.single` (`terraform state show`).  Its `terraform state mv` comes in Step 9.

Run no `terraform plan` or `apply` until Step 9: `main.tf` now passes slot variables the module
won't take until Step 8.

## Step 8 — Vendor

An already vendored module (Step 1) is re-vendored in place: `--revendor` refuses while any
file is drifted, so first restore or `--own` each drifted file `--status` lists, then run
`--revendor` and go to Step 9.  Otherwise:

1. `git mv modules/<template>` aside, outside `modules/`: `--revendor` refuses a module
   directory without a `module.yml` or with a `repo:`/`ref:` one.  A git URL source has
   nothing to move.
2. `subspace upgrade <env> --revendor` copies subspace's module into `modules/<template>`.
3. For each owned file: copy it from the old module source into `modules/<template>/`, bring
   it onto subspace's slot form, then `subspace upgrade <env> --own <file>`.
4. For each missing file the operator kept out: delete it from `modules/<template>/`, then
   `subspace upgrade <env> --own <file>`.
5. `terraform init -upgrade`.

## Step 9 — Apply the moves

The operator runs:

- **oxenwagen:** `subspace upgrade <env> --migrate`.  It applies the moves in one plan that must
  change no resource, and asks before applying.
- **workhorse:** the `terraform state mv` from its migration steps, then `terraform plan`, which
  must show no changes.

Read the output they paste back.  Any change beyond moves means Step 5 or Step 8 missed
something: find it in the plan with the operator.  When the moves are applied, delete the
`moved` blocks, `git rm` the old module source, and run `subspace upgrade <env> --status`: every
module file is managed or owned.

**Stop:** the operator commits.  The first upgrade follows `subspace upgrade`'s own steps.
