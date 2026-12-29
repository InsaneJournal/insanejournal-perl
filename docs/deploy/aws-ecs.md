# How InsaneJournal runs on AWS

This is a description of InsaneJournal's production setup, as one
example of running this code at scale. Nothing here is required: the
same image runs on a single server with Docker Compose (see
`docs/docker.md`) or on any container platform. Names and sizes are
illustrative.

## Overview

```
 visitors
    |
 Cloudflare  (DNS, TLS, cache, WAF, bot rules)
    |  Cloudflare Tunnel: no public inbound ports
 cloudflared tasks (ECS)
    |
 internal Application Load Balancer
    |
 web service (ECS Fargate, ARM)  ---  memcached (ElastiCache)
    |                                    |
 MariaDB: global DB + user clusters      |
    |                                    |
 worker services (ECS Fargate)  ---------+
 scheduled tasks (EventBridge -> ECS)
    |
 S3 (userpics, static files)   SES (mail)   SQS (bounces)
```

Everything runs in one AWS region, in private subnets. Only the load
balancer's listener faces the tunnel, and the tunnel is the only way in
from the internet.

## Images and releases

The image from `docker/Dockerfile` is built for ARM64 (Graviton) and
x86-64, then pushed to Amazon ECR. InsaneJournal's private code is
copied over it in a second build (see "Site-specific code" in
`docs/docker.md`).

Each build gets an immutable version tag (`v2.89.3`) plus two moving
tags:

- `latest`: the most recent build. The test site runs it.
- `prod`: the build promoted to production. The production web service,
  every worker and every scheduled task run it.

Promoting a release moves `prod` to an already-tested version and starts
a rolling deployment; rolling back moves it to the previous version.
Workers only ever run `prod`, so a test build can't process real jobs.

The base stage is rebuilt monthly without cache to pick up Ubuntu
security updates.

## Configuration

`ljconfig.pl` and `httpd.conf` live on an Amazon EFS file system, not
in the image. Each task mounts it read-only (with IAM authorisation and
encryption in transit) at `/config`, and the entrypoint copies the files
into place at start. The test and production sites use different files
on the same file system, chosen by the task definition.

Changing configuration means editing the file on EFS and restarting the
service (ECS "force new deployment"). Secrets such as the password
pepper and database passwords live only in that file.

AWS credentials come from the ECS task role; the code signs S3 and SES
requests itself (`LJ::AWS::SigV4`), so no keys are stored anywhere.

## Web tier

- An ECS service on Fargate, ARM64, behind an internal Application Load
  Balancer. Apache's prefork MPM holds one Perl interpreter per child,
  so tasks are sized by memory and `MaxRequestWorkers`.
- Step autoscaling on requests per task (from CloudWatch alarms on the
  load balancer), with a floor of a few tasks on regular (not Spot)
  Fargate so the site survives Spot reclaims.
- The test site is a separate, smaller service using the same databases
  and cache, reached on its own domain.
- `mod_remoteip` takes the client address from `X-Forwarded-For`,
  trusting only the load balancer's subnets.

## Edge

Cloudflare sits in front of both the site and its static files:

- DNS for the main and journal (`*.`) hostnames points at a Cloudflare
  Tunnel. `cloudflared` runs as a small ECS service inside the VPC and
  forwards to the internal load balancer, so nothing in AWS accepts
  connections from the internet.
- Cloudflare terminates TLS, caches static paths, and runs firewall
  rules for scanners, abusive networks and crawlers. A small Lambda
  function reads Cloudflare's firewall events and adds repeat offenders
  to a temporary block list.
- The account-management host (`auth.`) is never cached.

## Databases and cache

- MariaDB runs in Docker on EC2 instances: one global database (users,
  settings, site data) and several user clusters (journal entries,
  comments and other per-user data). Each user lives on one cluster,
  recorded in `user.clusterid`.
- AWS Backup snapshots the database volumes daily.
- memcached is an Amazon ElastiCache cluster shared by the web tier and
  workers.

## Background work

- **Workers**: one ECS service per script in `bin/worker/` (mail
  sending, notifications, friend changes, privacy changes, feed
  fetching, account expunging and so on). They mostly run on Fargate
  Spot. A worker stops taking jobs on SIGTERM and finishes the current
  one, which fits inside Spot's two-minute notice.
- **Scheduled tasks**: EventBridge rules start one-off ECS tasks that
  run `bin/ljmaint.pl` with a task name (cache cleanup, statistics,
  expiring suspensions, freeing old usernames and so on), from every
  15 minutes to monthly.
- **Long jobs** (bulk changes, migrations) run as one-off tasks rather
  than inside a service container, because a deployment or scale-in can
  stop a service task mid-job.

## Files

- Userpics and other uploaded files are stored in S3 and served through
  a CDN, with Cloudflare in front of it.
- Static files (`htdocs/img`, `stc`, `js`) are synced to S3 on each
  production release. The release script uploads changed files, then
  invalidates them in the CDN and purges them from Cloudflare.
- The test site serves static files from its own container, so
  front-end changes can be tested without touching production.

## Mail

- Outgoing mail goes through Amazon SES (`SendRawEmail`) from a custom
  MAIL FROM domain with SPF, DKIM and DMARC.
- SES sends bounces and complaints to SNS, then SQS; a worker reads the
  queue and records addresses that must not be mailed again.
- Incoming mail for site addresses is handled by a separate mail host.

## Monitoring

- Container logs go to CloudWatch Logs, one log group per service.
- EventBridge rules alert on failed deployments and on tasks that can't
  be placed.
- Custom metrics are kept to a minimum; detailed container metrics cost
  more than the rest of the monitoring together, so they are off.

## Infrastructure as code

The AWS and Cloudflare resources are managed with Terraform in a
separate, private repository. Deployments go to the test site first and
are promoted to production only after checking it.
