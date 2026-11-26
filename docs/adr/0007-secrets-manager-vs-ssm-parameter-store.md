# ADR 0007: Keep secret material in Secrets Manager and pass non-secret config as plain environment variables

**Status:** Accepted
**Date:** 2026-10-10 (recorded retrospectively against the as-built deployment)
**Related:** Diagram 1 (as deployed), ADR 0001 (Fargate over EC2), ADR 0003 (DynamoDB over RDS)

## Context

The container needs six pieces of configuration at runtime: four DynamoDB table names, the AWS region, the listening port, and the Paystack secret key.

Five of those are not secrets. A table name is not sensitive, and knowing it grants nothing without IAM permissions on the table, which the task role controls (ADR 0003). The sixth is a genuine credential: the Paystack secret key authenticates payment API calls and must never appear in a task definition, a log line, a repository or a terminal history.

ECS supports both kinds through the same task definition mechanism. The `environment` block carries literal values. The `secrets` block carries ARNs that the ECS agent resolves at task start, using the execution role's permissions, and injects as environment variables the application reads normally. Both Secrets Manager and SSM Parameter Store can be referenced from the `secrets` block.

So the question is not how to inject configuration. It is which store each value belongs in, and whether non-secret values gain anything from being stored externally at all.

The two stores differ in ways that matter here:

| | Secrets Manager | SSM Parameter Store (standard) |
|---|---|---|
| Cost | $0.40 per secret per month, plus $0.05 per 10,000 API calls | Free, up to 10,000 parameters |
| Encryption | Always encrypted with KMS | Optional (`SecureString` type) |
| Automatic rotation | Built in, via Lambda | Not supported |
| Cross-account access | Supported via resource policy | Not supported |

SSM parameters were created for the four table names and a payment callback URL during the build, at `/tenanthub/*`. They were never wired into the task definition.

## Decision

- **The Paystack secret key lives in Secrets Manager** (`tenanthub/paystack-secret-key`) and is injected through the task definition's `secrets` block as `PAYSTACK_SECRET_KEY`. It is the only entry in that block.
- **Table names, region and port are plain environment variables** in the task definition's `environment` block.
- Access is granted by the inline `SecretsManagerAccess` policy on `ecsTaskExecutionRole`, scoped to `secret:tenanthub/*`. Note the role: the **execution** role resolves secrets, because resolution happens in the ECS agent before the container starts, not in application code. The task role has no Secrets Manager permissions and does not need any.
- **The SSM parameters remain provisioned but unwired.**

The reasoning for the split is that externalising a non-secret adds an indirection and a dependency without adding protection. Reading table names from SSM would mean the execution role needs SSM permissions, task startup gains a dependency on another service being reachable, and a failure to resolve a parameter becomes a new way for a task to fail to start. What it would buy is the ability to change a table name without registering a new task definition revision, and that change is not one this deployment makes. The protection is in the IAM policy on the tables, not in the obscurity of their names.

## Alternatives Considered

### Everything in SSM Parameter Store, including the Paystack key as a SecureString

Standard-tier parameters are free, and a `SecureString` is KMS-encrypted, so this would have held the secret with adequate encryption at no monthly cost. On a $25/month budget, $0.40 is not nothing.

Rejected because the stores carry different intent and the task definition should say which kind of value each one is. Secrets Manager exists for credentials and its interface reflects that: rotation is built in, encryption is not optional, and `describe-secret` reports rotation state. Parameter Store is a configuration store where encryption is a per-parameter choice that can be forgotten. The $0.40 buys a store whose purpose is unambiguous, and that signal is worth more here than the saving. Rotation is also the thing that matters if this were ever a live key rather than a test key, and SSM cannot do it at all.

### Everything in Secrets Manager, including the table names

Would have put all configuration in one place with consistent encryption and one set of permissions.

Rejected on cost and on honesty. Five additional secrets at $0.40 each is $2/month to protect values that are not secret, and it would have misrepresented ordinary configuration as credential material. A reader of the task definition would learn nothing from seeing a table name listed as a secret.

### Table names in SSM, wired into the task definition's `secrets` block

The arrangement the SSM parameters were originally created for, and the reason they exist in the account.

Rejected for the reasons given under Decision: it adds a startup dependency and an IAM grant in exchange for a flexibility this deployment does not use. Worth noting that at a larger scale the trade flips. With several environments sharing one task definition family, parameterising environment-specific values is exactly right, and this conclusion would not hold.

## Consequences

### Positive

- **The task definition documents which values are sensitive.** A single entry in the `secrets` block and six in `environment` makes the classification legible at a glance, with no need to check a store to know which is which.
- **The secret never appears in the task definition, the repository or a log.** Only its ARN does. Resolution happens in the ECS agent, and the plaintext exists only in the container's environment.
- **Execution role and task role stay cleanly separated.** The execution role reaches Secrets Manager; the task role reaches DynamoDB. Neither can do the other's job, which is the separation ADR 0001 set up.
- **Cost is $0.40 per month, and it is the only standing charge in the configuration layer.**

### Negative

- **Changing a table name requires a new task definition revision and a service update.** With values baked into the task definition there is no way to change configuration without a deploy. Acceptable here because table names are fixed, and it is the direct trade accepted above.
- **The SSM parameters are provisioned but not in the runtime path.** Five parameters sit at `/tenanthub/*` holding the table names and the payment callback URL, and the task definition does not read them. They are retained deliberately rather than deleted: they are the configuration store this deployment would externalise into the moment there is a second environment, and the Parameter Store side of that design is built and verifiable now rather than hypothetical. They cost nothing, and the parameter hierarchy is a working demonstration of the pattern even though the current single-environment deployment does not need the indirection. The thing to avoid is implying they are live, so Diagram 1 greys out SSM Parameter Store with no arrows, and this record and the diagram agree.
- **Rotation is available but not configured.** The reason for choosing Secrets Manager over a `SecureString` is a capability the deployment does not currently use. The Paystack key is a test key and has never been rotated, so the justification is about what the store is for rather than about something demonstrated.
- **Any value in the `environment` block is visible to anyone who can describe the task definition.** `ecs:DescribeTaskDefinition` is a read-only permission that is easy to grant broadly, and it exposes every plain environment variable. Correct here because none are sensitive, but it is a property worth knowing before putting anything marginal in that block.
- **Secret resolution is a task startup dependency.** If Secrets Manager is unreachable or the execution role's permission is wrong, the task fails to start rather than starting degraded. The failure appears in the ECS service event stream, not in the application logs, which is a non-obvious place to look the first time it happens.

## Sources

- Secrets Manager and Parameter Store pricing and feature comparison: [AWS Secrets Manager vs Parameter Store](https://www.factualminds.com/blog/aws-secrets-manager-vs-parameter-store-when-to-use-which/)
