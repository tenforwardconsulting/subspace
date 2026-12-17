# Subspace

[![Gem](https://img.shields.io/gem/v/subspace.svg)](https://rubygems.org/gems/subspace)

Subspace is a rubygem meant to make provisioning as easy as Capistrano makes deploying.

http://tvtropes.org/pmwiki/pmwiki.php/Main/SubspaceAnsible

It is powered by [Ansible](https://www.ansible.com/). Most of the roles require
you to [configure variables](https://docs.ansible.com/ansible/latest/user_guide/playbooks_variables.html) that the role uses.

## Installation

First, install ansible (>2.0)

- OSX: `brew install ansible`
- Linux: `apt-get install ansible`

Add this line to your application's Gemfile:

```ruby
gem 'subspace'
```

Or install it yourself from the command line: `$ gem install subspace`

### Mitogen

> [!CAUTION]
> ***Mitogen is currently broken! It doesn't support the latest ansible version.***

Optionally, you can install a python/pip package called "Mitogen" which dramatically speeds up running ansible over ssh.  See [Here](https://github.com/mitogen-hq/mitogen/blob/master/docs/ansible_detailed.rst) for details.

    pip install mitogen

Subspace will try and detect if mitogen is present and use it if it can.  If mitogen causes problems (sometimes it can cause problems depending on the system versions, and particularly when brand new versions of ansible come up and it hasn't updated), you can disable it:

    DISABLE_MITOGEN=1 subspace provision env

## Topologies

Subspace manages AWS infrastructure with terraform, using one of two bundled modules:

- **workhorse** - a single EC2 server running the app, workers and postgres.
- **oxenwagen** - web servers behind a load balancer and separate worker servers, with RDS, ElastiCache and S3.

You choose one per environment when you run `subspace init`.

## Usage

### `subspace init`

Initialize the project for subspace. Creates `config/subspace` with all necessary files.

Subspace 3 supports terraform.  You will need to create an IAM user manually with administrative access to the target AWS environment for terraform.

#### Other Requirements

- [JQ](https://formulae.brew.sh/formula/jq)
- [Terraform](https://developer.hashicorp.com/terraform/tutorials/aws-get-started/install-cli)
- [AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html#getting-started-install-instructions)

#### Setup AWS Profile

`aws configure --profile profile_name`

Subspace expects the `profile_name` to be `subspace-{project name}`.

#### `init` Options

Check [`cli.rb init`](/lib/subspace/cli.rb#L35) for all available options when initializing a new subspace project.

Running `subspace init` with no options initializes both ansible and terraform. Pass `--ansible` or `--terraform` to run only one of them.

##### `--env`
The environment will default to `dev` unless you pass in `--env [env name]`

##### `--template`
The terraform module to use, `workhorse` or `oxenwagen`. You will be asked if you don't pass it.

### `subspace bootstrap <environment>`

Ensures the $HOME/.ssh directory is present and ensures python is installed.
Python is required to be installed on the remote server for the `provision`
command to work.

### `subspace provision <environment>`

Runs the playbook at `config/subspace/<environment>.yml`.

You can pass certain options through to the `ansible-playbook` command. See [the
provision command](lib/subspace/commands/provision.rb) for the current list.

At the time of this writing, we pass through the `ansible-playbook` "tags",
"start-at-task", "private-key" and "limit" options. The tags option is probably the most useful.

e.g. To run only the alienvault tasks (all of which have been tagged with the
'alienvault' tag): `subspace provision staging --tags=alienvault`

#### Tagged roles

| Role       | Tags             | Comment                                                        |
| ---------- | ---------------- | -------------------------------------------------------------- |
| alienvault | alienvault       | All tasks in the alienvault role have been tagged 'alienvault' |
| common     | upgrade          | runs apt-get update and apt-get upgrade                        |
| common     | authorized\_keys | updates the authorized\_keys file for the deploy user          |
| rails      | appyml           | writes `application.yml` from the template and secrets         |
| monit      | monit            | All tasks in the monit role have been tagged 'monit'           |

### `subspace maintain <environment>`

Runs the playbook at `config/subspace/<environment>.yml` but only the tasks tagged with "maintenance".

You can pass certain options through to the `ansible-playbook` command. See [the
maintain command](lib/subspace/commands/maintain.rb) for the current list.

At the time of this writing, we pass through the `ansible-playbook` "limit" option.

e.g. To run only on the host "prod-web1": `subspace maintain production --limit=prod-web1`

### `subspace maintenance_mode <environment> --on`

This sets up nginx to return all requests as 503 and serve only the
static page at `/u/apps/{{project_name}}/current/public/maintenance.html`
which must be checked into your project and deployed to the server.

`--on` and `--off`, defaults to off.

Only works for hosts using the `nginx` role, but you can pass in your entire environment. Running it on worker servers won't hurt anything.

MUST be turned off manually by running `subspace maintenance_mode <environment> --off`, even a deploy will not disable maintenance mode.

### `subspace tf <environment>`

Runs a terraform plan for the environment, with the option to apply it after review.

### `subspace ssh <host>`

ssh to a server as the administrative user. Pass `--user deploy` to connect as a different user.

### `subspace exec <host-spec> "<statement>"`

Runs `<statement>` on every host matching `<host-spec>`.

### `subspace inventory <command>`

- `capistrano` - generate `config/deploy/<env>.rb`. Requires `--env`.
- `list` - list the current inventory as understood by subspace.
- `keyscan` - update `~/.ssh/known_hosts` with new host key fingerprints.

### `subspace override <role>`

Copies one of the bundled roles to `config/subspace/roles/<role>` so you can modify it.

### `subspace configure`

Regenerates the ansible configuration files. You don't normally need to run this.

### `subspace upgrade <environment>`

Replaces an environment's servers with new ones built from a current AMI. Both
topologies are supported, but the steps differ, so follow the section for yours below.

The upgrade is split into steps so you can verify or do manual steps in between.
`subspace upgrade <env>` with no step (or `--status`) shows the current phase and the next step.

Current status is in `config/subspace/terraform/<env>/upgrade.yml`. Each command will
throw an error if this file has not recorded the previous phase. If `--launch`, `--cutover`
or `--finalize` is interrupted once terraform has started applying, re-run the same command
to finish it.

`--check` refuses to run an upgrade against anything whose terraform state doesn't look like
the topology, and it requires a terraform module vendored by subspace.

`--abort` destroys the new servers and leaves the environment on the old ones. It only exists
until traffic has moved to the new servers. After that, the new servers hold the only current
state, so there is no undo: fix forward, or sort it out by hand.

Every step applies a reviewed terraform plan, and `apply!` refuses any plan that touches an
address the step did not ask for.

`--revendor` updates the vendored module file by file, using `module.yml` to know which files
are subspace's.  To customize one, edit it and run `subspace upgrade <env> --own <file>`:
`--revendor` then leaves it alone and prints upstream changes to it as a diff.  `--check` and
every phase refuse while a file subspace manages has been edited, and `--status` lists every
file's state.

#### Workhorse

Older workhorse environments get printed migration instructions;
`subspace upgrade <env> --revendor` automates the file-copying part.

Back your database up yourself before you start, and verify the dump by restoring it
locally - a dump nobody has restored isn't a backup.

    subspace upgrade <env> --check            # is this environment upgradeable?
    subspace upgrade <env> --revendor         # only if --check says the terraform module is too old
    subspace upgrade <env> --init             # record the start of an upgrade
    subspace upgrade <env> --launch --ubuntu-release <release>  # build the new server in terraform
                                              # put a fresh tailscale_auth_key in the vault
    subspace upgrade <env> --provision        # bootstrap/provision it and join the tailnet, re-run until it succeeds
    bundle exec cap <env>_upgrade deploy      # deploy the commit the old server runs, then verify it by hand; don't push to the deploy branch until --copy-db is done
    subspace upgrade <env> --copy-db          # maintenance window opens: copy the db across
                                              # then verify the new server on its own IP
    subspace upgrade <env> --cutover          # move the elastic IP, window closes
    subspace upgrade <env> --stop             # dump the old server's database and stop it, then check everything still works
    subspace upgrade <env> --finalize         # destroy the old server

The maintenance window is split across two commands. `--copy-db` stops puma, the
workers and cron on the old server, moves the data, and stops. The new server is reachable on its own public address,
while users still see the maintenance page. Verify it properly there then
run `--cutover`. If it doesn't look right, `--abort` puts the old server back.

`--stop` dumps the old server's database into `db/backups/`, then stops the old server
without destroying it, so anything still depending on it breaks while it can be started
again from the AWS console. `--finalize` only runs after it. `--cutover` and `--stop` warn
when the new server isn't running a worker the old one ran before `--copy-db`.

`--copy-db` checks that the old server really is returning its maintenance page before it
copies anything, so your app needs a `public/maintenance.html` deployed.

The copy runs straight from the old server to the new one using your forwarded ssh agent,
so `--copy-db` adds `subspace.pem` to it for the duration and checks that path works before
the window opens.

Only the database and the Let's Encrypt certificates move. `--check` and `--init` refuse to
start while the old server's `shared/` holds files beyond what subspace provisions and a
deploy rebuilds (logs, tmp, bundle, compiled assets, `database.yml`, `application.yml`,
puma config, db backups), since `--finalize` destroys them with the server. Move uploads
to S3 first.

Redis is not copied either. Jobs still queued, scheduled or retrying in the old server's
redis when its workers stop are lost at `--finalize`, so check it is empty first.

The elastic IP is never replaced, so the cutover moves no DNS. `--provision` copies the
Let's Encrypt certificates from the old server before provisioning the new one, so it
serves your domain over TLS on its own address. `--cutover` checks that before it moves
the IP.

Recovery:

    subspace upgrade <env> --abort               # before a cutover: destroy the new server
    subspace upgrade <env> --close-instance-ssh  # close the temporary ssh path between the servers

`--abort` is available until the elastic IP has moved. That covers the cases worth
automating: the database copy failing, or the copied data not looking right when you
verify it. If the maintenance window is open, it also starts the old server back up and
takes it out of maintenance mode.

#### Oxenwagen

The first time you upgrade an oxenwagen environment, run a one-time migration that converts
the terraform config from `count`-based instance definitions to slot maps. Run these in order:

    subspace upgrade <env> --migrate           # prints config to paste, read from live state
                                               # (terraform cannot show old state once the source changes)
    # paste the printed config into config/subspace/terraform/<env>/main.tf
    subspace upgrade <env> --revendor          # refuses until the config is pasted
    terraform -chdir=config/subspace/terraform/<env> init
    subspace upgrade <env> --migrate           # applies moves and outputs, one reviewed plan

Then delete the `moved` blocks and commit.

Once the config is migrated, the upgrade sequence is:

    subspace upgrade <env> --check             # is this environment upgradeable?
    subspace upgrade <env> --init              # record the start of an upgrade
    subspace upgrade <env> --launch --ubuntu-release <release>  # build the new server set in terraform
                                               # put a fresh tailscale_auth_key in the vault
    subspace upgrade <env> --provision         # bootstrap/provision them and join the tailnet, re-run until it succeeds
    bundle exec cap <env>_upgrade deploy       # deploy the commit the old servers run; don't push to the deploy branch until --cutover is done
                                               # verify each web server over an ssh tunnel, and check jobs on the new workers aren't failing
    subspace upgrade <env> --cutover           # attach new servers to load balancer and remove the old ones
    subspace upgrade <env> --stop              # stop the old servers without destroying them, then check everything still works
    subspace upgrade <env> --finalize          # destroy the old servers

New web servers stay out of the load balancer until `--cutover`, which attaches them,
waits for AWS to report them healthy, then drains and removes the old ones. There is no
maintenance window and no database copy: the database is RDS and uploads are S3, so
nothing moves.

Cron is masked on the new workers from `--provision` until `--cutover`, because jobs
lock themselves but cron entries do not.

`--abort` is available until `--cutover` finishes, including after an interrupted `--cutover`.

**Two things that will trip a first real run:**

1. RDS applies minor version upgrades on its own, so a `database_engine_version` pinned to
   what was provisioned leaves a permanent non-empty plan and `--check` refuses to start.
   Update the pin to what RDS is actually running, apply, then upgrade.

2. Every instance needs an elastic IP because the subnets have no NAT gateway, so an
   upgrade holds two full sets at once. The default regional quota is 5; a three-server
   environment needs 6. `--check` reports this before `--launch` rather than during it.

The RDS instance, ElastiCache cluster, S3 bucket, IAM user, ACM certificate, load
balancer itself and the VPC are never in any phase's plan.

If the workers run the redis role instead of using ElastiCache, the new workers' redis
starts empty on a new private IP. `--launch` prints the old and new addresses: replace
the old one wherever the app names it (`redis_bind`, `REDIS_URL`, `cable.yml`) before
`--provision`. Jobs left in the old workers' redis are lost at `--finalize`.

### `subspace db_copy --from <host> --to <host>`

Copies a postgres database between two servers, streaming `pg_dump | pg_restore`
directly between them over their private network using your forwarded ssh agent, so no
server-to-server credential is ever created and the bytes don't go through your uplink.
It works only on workhorse environments, whose servers run postgres. The two hosts must be
able to reach each other with `allow_instance_ssh = true` applied; `subspace upgrade <env>
--copy-db` opens that path for the duration of the copy.

It refuses to copy from a host that is still serving traffic, or onto a database that
already holds data, unless you pass `--force`. It prints both servers' `SELECT
version()` before starting so a major postgres version jump is visible beforehand, and
each table's last id (or row count, for tables without an id) on both servers
afterwards as a completeness check.

### `subspace secrets <environment> [--edit] [--create]`

The `secrets` command will manage encrypted secrets for different environments.  The default action is simply to show the secrets defined for an environment.  Pass --edit to edit them in the system editor (vim, etc).

This uses `ansible-vault` under the hood and requires a vault password file.  You will need to get the `.vault_pass` from a teammate out of band (1password, sticky-note, etc), and put it into `config/subspace/.vault_pass`

These secrets are used during provisioning to populate variables in a few different places:
1. `config/application.yml`, which uses the `figaro` gem to manage environment variables in rails.
2. `config/database.yml`, which handles the database connection password.

Subspace uses a template file in `config/subspace/templates/application.yml.template` that contains environment variables for all environments.  If you have non-secret variables that change based on the target server, you can simply put that in plaintext in the template file. This was designed so the configuration that is not secret is visible and version controlled, while the secret values are stored in the vault files for their environments.

NOTE: application.yml should be in the `.gitignore`, since subspace creates a new version on the server and symlinks it on top of whatever is checked in. You should make changes to the template file instead, which should be checked in to version control.

The default template created by `subspace init` looks like this:

```
# These environment variables are applied to all environments, and can be secret or not

# This is secret and can be changed on all three environment easily by using subspace secrets <env> --edit
SECRET_KEY_BASE: {{secret_key_base}}

# This is not secret, and is the same value for all environments
ENABLE_SOME_FEATURE: false

development:
  INSECURE_VARIABLE: "this isn't secret"

staging:
  INSECURE_VARIABLE: "but it changes"

production:
  INSECURE_VARIABLE: "on different servers"

```

You can also use this command to automatically create a local version of `config/application.yml` based on the template and encrypted secrets for a specific environment.

    # Create a local copy of config/application.yml with the secrets encrypted in secrets/development.yml
    $ subspace secrets development --create

This can get you up and running quickly in development securely.

### `subspace completion [bash|zsh]`

Prints a shell completion script that tab-completes subspace commands, and inventory host names for `ssh`, `exec` and `bootstrap` (via `subspace hosts`).

    # ~/.bashrc
    eval "$(subspace completion bash)"

    # ~/.zshrc, after compinit
    eval "$(subspace completion zsh)"

## Procedure for updating on projects

When subspace is updated, you should also update it for projects that use it. If subspace is locked to a specific version in a project's gemfile, you'll need to update that to the new release number, first. Make sure this won't introduce any breaking changes by [looking at the changelog](https://github.com/tenforwardconsulting/subspace/blob/master/CHANGELOG.md).

* `bundle update subspace`

Then,

* `subspace provision production`

If you get an error saying you need a vault password file, you need to get it from someone on the team (see above). You might also need to update `ansible`.

You'll want to do this for each environment (ie: `subspace provision qa`, etc.). Best to start with staging and work your way up.

## Host configuration

We need to know some info about hosts, but not much.  See the files for details, it's mostly the hostname and the user that can administer the system, eg `ubuntu` on AWS/ubuntu, `ec2-user`, or even `root` (not recommended, but used on linode/Digital Ocean)

## Roles

This is a description of all the roles that are included by installing subspace, along with their configuration.

### alienvault

Fixes CVEs on remote servers by installing updated versions of packages
depending on the operating system version.

Each CVE fix is tagged by the CVE name so updates can be targeted to a specific
vulnerability.

Variables: None

### apache

The most important file for an apache install is the "project.conf" file that gets created in `sites-available` and symlinked to `sites-enabled`.  This is generated in a sensible way, but if you want to customize it you can do so by setting this variable to anything other than "project.conf":

    apache_project_conf: my_custom_configuration.conf

Then place my_custom_configuration.conf in config/subspace/templates/my_custom_configuration.conf.  This will still get copied to the server as `sites-available/{project_name}.conf`

Apache also supports canonicalizing the domain now, so if you always want to redirect to WWW for example, simply add a variable:

    canonical_domain: "www.example.com"

### collectd

Collectd is a super useful daemon that grabs and reports statistics about a server's health.  Adding this role will make your server start reporting to a [graphite](https://graphiteapp.org/) server that you specify, and you can make cool graphs and data feeds after that using something like [Grafana](https://grafana.com/)

    graphite_host: graphite.example.com
    graphite_port: "2003"

Aside from basic statistics like free memory, disk, load averages, etc, we have some custom things:

1. If Postgres and delayed job are installed, it will collect stats on number of outstanding delayed jobs.
  a. If you have pg on a different server or in RDS, you can set this manually:

    collectd_pgdj: true

2. If apache is installed, it will collect stats from the /server-status page
3. If nginx is installed, it will collect stats from the "status port"
4. If you're using our standard lograge format, you can enable lograge collection which will provide stats on request count and timers (db/view/total)

    rails_lograge: true

### common

This role should almost always be there.  It ties a bunch of stuff together, runs apt-get update or yum upgrade, sets hostnames, and generally makes the server sane.

    project_name: my_project
    swap_space: 512M
    deploy_user: deploy

Note: we grant the deploy user limited sudo access to run `service xyz restart` and also add it to the `adm` group so it can view logs in `/var/log`.

### delayed_job

Installs a systemd service for each delayed_job worker, `delayed_job_<queue><n>`, grouped
under `delayed_job.target`. Provisioning enables them but starts nothing, because they run
from the deployed release: your deploy starts them. You MUST set the `job_queues` variable
as follows:

    job_queues:
      - default
      - mailers
      - exports

If you want to have multiple workers for a single queue, just add the queue name
multiple times:

    job_queues:
      - default
      - mailers
      - exports
      - exports
      - exports

Please note that by default, delayed job does not set a queue (eg it uses the "null" queue). You MUST also add an initializer to your rails app where you set the default queue name to "default" (or some other queue).  Otherwise, the named queue workers managed by this role will not process the "null" queue.

    # config/initializers/delayed_job.rb
    Delayed::Worker.default_queue_name = 'default'

Restart the workers from your capistrano restart task through the target, which starts every
worker provisioning installed, including ones that have never run:

    execute :sudo, :systemctl, :restart, "delayed_job.target"

Don't restart them with a glob such as `systemctl restart 'delayed_job*'`: a glob skips
workers that aren't already running, so a new server's workers never start.

Each worker's name includes its position in `job_queues`, and provisioning stops and removes
any worker the list no longer names. Deploy after changing `job_queues`: provisioning starts
none of the renamed workers.

Defaults:

    delayed_job_command: bin/delayed_job

### letsencrypt

This creates a single certificate for every server alias/server name in the configuration file.

    letsencrypt_email: "me@example.com"
    server_name: app.example.com

If you'd like more control over the cert, you can customize the variable `le_ssl_cert` as follows:

    le_ssl_cert:
      cert_name: "{{server_name}}"
      preferred_challenges: "http"
      plugin: standalone
      domains: "{{ [server_name] + server_aliases }}"

For example, to force a manual DNS challenge you can do the following:

    le_ssl_cert:
      cert_name: star_example
      preferred_challenges: dns
      plugin: manual
      domains:
        - example.com
        - "*.example.com"

(you will need to futz around the first time and manually install the DNS record, but it should work on renewals)

Note that this role needs to be included _before_ the webserver (apache or nginx) role

### logrotate

Installs logrotate and lets you configure logs for automatic rotation.  Example config for rails:

    logrotate_scripts:
      - name: rails
        path: "/u/apps/{{project_name}}/shared/log/{{rails_env}}.log"
        options:
          - weekly
          - size 100M
          - missingok
          - compress
          - delaycompress
          - copytruncate

### memcache

Installs memcache on the server.  By default, memcache will only listen on localhost which needs to be changed if other servers needs to connect.

    # Default Value
    memcache_bind: "127.0.0.1"

    # bind to all interfaces
    memcache_bind: "0.0.0.0"

### newrelic-infra
This role will install the next-gen "Newrelic One" infrastructure agent which can perform a few different functions for newrelic.  The previous "newrelic" role is deprecated.

Variables:

    # Required, the newrelic license key you get after signing up.
    newrelic_license: "longhashthingyougetfromnewrelichere"
    # Optional - send logs to newrelic one's log aggregator.
    newrelic_logs:
      - name: rails-production
        path: /u/apps/blah/shared/log/production.log
      - name: nginx-error
        path: /var/log/nginx/error.log

### nginx-rails

Configures nginx to look at localhost:9292 for the socket/backend connection.  If you need to do fancy stuff you should simply override this role

    subspace override nginx-rails

defaults are here, we'll probably add more:

    client_max_body_size: 4G
    ssl_force_redirect: true
    default_server: true
    keepalive_timeout: 10
    extra_nginx_config: ""

Optional variables:

    asset_cors_allow_origin: Set this to set the Access-Control-Allow-Origin for
    everything in /assets.

    nginx_proxy_read_timeout: Set [proxy_read_timeout](https://nginx.org/en/docs/http/ngx_http_proxy_module.html#proxy_read_timeout). This is in seconds. You probably only want to change this if using rack-timeout (although I may be wrong). If using rack-timeout, it should be slightly higher than the rack-timeout timeout. I'm doing 5 seconds higher, but that was arbitrarily chosen.

    ssl_force_redirect: redirect all HTTP traffic to HTTPS on the same host.  Defaults to true and only applies if ssl_enabled is also true.
    extra_nginx_config: anything else you want to configure in the main nginx config block, formatted like:
    extra_nginx_config: |
      proxy_http_version 1.1;
      chunked_transfer_encoding off;
      proxy_buffering off;
      proxy_cache off;

### nodejs

Used to install different versions of NodeJS. This uses NodeSource's apt repositories. You must define a variable called `nodejs_version` and choose a major version supported by NodeSource:

    nodejs_version: 14.x
    nodejs_version: 17.x
    nodejs_version: lts
    nodejs_version: current

The full list of distributions is here: https://github.com/nodesource/distributions#installation-instructions

### postgresql

Sets up a postgres *server* - only use this on the database machine.

    backups_enabled: true
    s3_db_backup_bucket: disabled
    s3_db_backup_prefix: "{{project_name}}/{{rails_env}}"
    database_user: "{{project_name}}"

### puma
Use the puma app server for your rails app.  Usually combined with nginx to serve as a static file server and reverse proxy.

**Prerequisites:**
  - add `gem puma` to your gemfile
  - add `config/puma/` to the `linked_dirs` config in capistrano's `deploy.rb`

This role will generate a reasonable `puma.rb` and configure it to be controlled by systemd.

**Variables:**

    puma_workers: 1        # Puma process count (usually == vCPU count)
    puma_min_threads: 4    # Min threads/process
    puma_max_threads: 16   # Max threads/process

    puma_max_memory: 1.5G  # Use cgroups via systemd to limit memory
    puma_max_cpu: 80%      # Use cgroups via systemd to set a CPU quota

### rails

Provisions for a rails app.  This one is probably pretty important.

We no longer provide default values, so make sure to define all the following variables:

    rails_env: production
    database_pool: 5
    database_name: "{{project_name}}_{{rails_env}}"
    database_user: "{{project_name}}"
    database_host: localhost
    database_adapter: postgresql
    database_password: # usually defined in the encrypted vault
    job_queues:
      - default
      - mailers

### redis

Installs redis on the server.

    # Change to * if you want this available everywhere instead of localhost
    redis_bind: 127.0.0.1

As of Subspace 3.0, this uses the official redis apt repo instead of the debian/ubuntu ones.  If you previously had installed redis from the distro, you will need to manually uninstall, purge, and reinstall.  This should not delete any data but back it up just in case.

    sudo apt-get purge redis-server
    sudo apt-get install redis-server

### resque

Install monitoring and automatic startup for resque workers via monit. You MUST set the `job_queues` variable as follows:

    job_queues:
      - default
      - mailers
      - exports

    redis_bind: "*"

### ruby-common

Installs ruby on the machine.  You can set a version by picking off the download url and sha hash from ruby-lang.org

    ruby_version: ruby-2.4.1
    ruby_checksum: a330e10d5cb5e53b3a0078326c5731888bb55e32c4abfeb27d9e7f8e5d000250
    ruby_download_location: 'https://cache.ruby-lang.org/pub/ruby/2.4/ruby-2.4.1.tar.gz'
    bundler_version: 2.0.1

### sidekiq

This will install a monit script that keeps sidekiq running.  We spawn one sidekiq instance that manages as many queues as you need.  Variables of note:

    # Process these queues on this server
    job_queues:
      - default
      - mailers

    # Number of sidekiq *processes* to run
    sidekiq_workers: 1

* Note that as of v0.4.13, we now also add a unique job queue for each host with its hostname.  This is handy if you need to assign a job to a specific host.  In general you should use named queues, but occasionally this is useful and there's no harm in having it there unused.

Sidekiq uses redis by default, and rails connects to a redis running on localhost by default.  However, this role does not depend on redis since in production it's likely redis will be running elsewhere.  If you're provisioning a standalone server, make sure to include the redis role.

### tailscale

This installs/updates the Tailscale package, and adds/authenticates servers to the 10FW Tailnet.

**Prerequisites:**
- Create an auth key within tailscale, appropriately tagged & granted ACL access for the given project.
- Add `tailscale_auth_key` to the secrets vault for the environment you wish to provision.

**Recommendations:**

At the top of `config/subspace/{env}.yml`, add a separate block to allow the tailscale role to execute before all other roles. When the tailscale package is updated, the ssh connection will be broken, and it's best to get this out of the way first thing during a maintain or provision.

**Force Reauthentication:**

To force authentication with the tailnet, use the following tag when provisioning:

    subspace provision {env} --tags=tailscale_reauth

### Other Internal Roles

Since ansible doesn't support versioning of roles, we cloned the role here so that it doesn't change unexpectedly.  We expect to update from upstream occasionally, please let us know if we're missing something we should have.

You should not include these roles directly in your subspace config files.  For example, instead of including `zenoamaro.postgresql`, simply include our `postgresql` role which depends on zenoamaro's role.

Thanks to the following repositories for making their roles available:
* https://github.com/zenoamaro/ansible-postgresql
* https://github.com/mtpereira/ansible-passenger

## Directory Structure

`ansible/roles`

Contains all of our custom roles. When the gem is installed and `subspace init`
is run, the newly created `ansible.cfg` will be configured to look for these
roles.

`template`

Contains the template files that get copied over when `subspace init` is run.

## Development

After checking out the repo, run `bin/setup` to install dependencies. Then, run `rake spec` to run the tests. You can also run `bin/console` for an interactive prompt that will allow you to experiment.

To install this gem onto your local machine, run `bundle exec rake install`. To release a new version:

  1. update the version number in `version.rb`
  2. `gem build subspace.gemspec`
  3. `gem push subspace-x.y.z.gem`

## Contributing

Bug reports and pull requests are welcome on GitHub at https://github.com/tenforwardconsulting/subspace. This project is intended to be a safe, welcoming space for collaboration, and contributors are expected to adhere to the [Contributor Covenant](http://contributor-covenant.org) code of conduct.

## License

The gem is available as open source under the terms of the [MIT License](http://opensource.org/licenses/MIT).
