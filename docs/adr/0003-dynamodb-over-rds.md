# ADR 0003: Use DynamoDB as the data store instead of a relational database

**Status:** Accepted
**Date:** 2026-10-08 (recorded retrospectively against the as-built deployment)
**Related:** Diagram 1 (as deployed), ADR 0004 (DynamoDB Gateway Endpoint), ADR 0002 (public subnets, no NAT Gateway), ADR 0011 (teardown and spinup for cost control)

## Context

TenantHub stores four entities: tenants, projects, tasks and payments. The application's data layer is built on the AWS SDK DynamoDB document client, and the data layer itself was outside the scope of this deployment. Changing the data store therefore means rewriting application code, not reconfiguring infrastructure.

That constraint does not settle the question on its own. Two things still had to hold for DynamoDB to be the right store to deploy against: the access patterns had to suit a key-value model, and the operating cost had to fit a $25/month budget on an environment that is torn down between sessions.

The access patterns are all key-based lookups scoped to an owning entity:

- Fetch one tenant by its identifier.
- List the projects belonging to a tenant.
- List the tasks belonging to a project.
- List the payment records belonging to a tenant.

There are no joins, no aggregate reporting, no ad hoc querying, and no transactional writes spanning entities. Every read is reachable from a known partition key.

The cost shape matters as much as the data shape. The environment spends most of its life scaled to zero. A relational instance bills by the hour whether or not anything is talking to it, so a database that keeps charging while the compute tier is switched off undermines the entire cost posture established in ADR 0011.

## Decision

Use **DynamoDB** with four tables, all in **on-demand (PAY_PER_REQUEST)** billing mode and no secondary indexes:

| Table | Partition key | Sort key |
|---|---|---|
| `tenanthub-tenants` | `tenantId` | none |
| `tenanthub-projects` | `tenantId` | `projectId` |
| `tenanthub-tasks` | `projectId` | `taskId` |
| `tenanthub-payments` | `tenantId` | `paymentId` |

Access from the application is granted by the `DynamoDBAccess` inline policy on `ecsTaskRole-tenanthub`, scoped to the resource pattern `table/tenanthub-*` and to six actions: `PutItem`, `GetItem`, `Query`, `Scan`, `UpdateItem` and `DeleteItem`.

Table names reach the container as plain environment variables in the task definition rather than through SSM Parameter Store. They are not secrets, and the indirection would add a lookup without adding protection (see ADR 0007).

## Alternatives Considered

### Amazon RDS running PostgreSQL

The conventional choice, and the one that suits the data model better on paper: projects belong to tenants and tasks belong to projects, which is a relational shape expressed naturally by foreign keys.

Rejected on three independent grounds, any one of which would have been sufficient:

1. **Fixed hourly cost.** A `db.t3.micro` runs continuously and bills continuously, plus storage. It cannot be scaled to zero between sessions the way an ECS service can, so it would become the single largest standing line item in a $25/month budget.
2. **It drags the networking decision with it.** An RDS instance belongs in the private subnets behind a DB subnet group. Reaching it is fine, but operating it, running migrations, inspecting data, connecting a client, requires either a bastion host or a NAT path, both of which carry the costs ADR 0002 was written to avoid.
3. **Connection management from Fargate.** Relational connections are a finite pooled resource, and tasks that scale in and out hold connections across their lifecycle. DynamoDB is accessed over HTTPS with no connection state to manage, which removes a class of problem rather than solving it.

### DynamoDB with provisioned capacity instead of on-demand

Provisioned mode carries a standing free tier allowance of 25 read and 25 write capacity units, which would have made the tables nominally free.

Rejected because provisioned capacity requires a traffic baseline to size against, and this workload has none. Demand arrives in bursts during testing and sits at zero the rest of the time. On-demand bills per request and falls to nothing when idle, which matches both the traffic shape and the teardown pattern. Paying a small amount for requests actually made is preferable to guessing at a capacity figure that would be wrong in both directions.

## Consequences

### Positive

- **Zero cost at rest.** On-demand tables with no traffic cost nothing beyond stored data. The data tier survives teardown cycles without being torn down, so test data persists between sessions while the compute tier does not.
- **No database to operate.** No instance, no patching, no backup window, no subnet group, no parameter group, no failover configuration.
- **The data tier is independent of the VPC design.** Because DynamoDB is reached as a regional service endpoint rather than as a host inside a subnet, the networking decisions in ADR 0002 do not constrain it. A relational store would have coupled the two.
- **Tenant scoping is expressible in IAM.** The task role is restricted to the `tenanthub-*` table pattern, so the application's credentials cannot reach any other table in the account.

### Negative

- **Tenant isolation for tasks is enforced by application code, not by the key schema.** The `tenanthub-tasks` table is partitioned by `projectId`, not by `tenantId`. Nothing in the key structure prevents a task lookup crossing a tenant boundary if the application passes the wrong project identifier. The other three tables are partitioned by `tenantId` and do carry that protection structurally. This is the most important limitation in the design and the one most likely to be probed, because "multi-tenant" implies isolation that the schema only partly provides.
- **IAM cannot scope access per tenant.** The task role grants access to whole tables. DynamoDB supports fine-grained access control using leading keys, which would allow per-tenant credential scoping, and it is not in use here. Isolation is therefore a property of correct application logic rather than of enforced infrastructure.
- **No joins and no cross-entity queries.** Answering "every task across every project for this tenant" requires either a `Scan` with a filter or a global secondary index. Neither exists, so that question is currently expensive to answer.
- **New access patterns require schema work.** With no GSIs, any query that does not start from an existing partition key means adding an index or scanning the table. Relational stores absorb unanticipated queries; this design does not.
- **Reads are eventually consistent by default.** Strongly consistent reads are available on request but cost more and are not used. For this workload the window is irrelevant, but the behaviour is a property of the store rather than a configuration oversight.
- **Key design is effectively permanent.** Changing a partition key is a data migration, not an `ALTER TABLE`. Decisions made at table creation are the ones the application lives with.
