# Security

The security posture of the TenantHub deployment: what is enforced, how, and what is not.

This document describes a portfolio environment holding no real tenant data, built under a $25/month budget. Several controls a production system would require are absent for reasons recorded in [`production-readiness.md`](production-readiness.md). The gaps are stated here alongside the controls rather than left for a reader to discover.

---

## Identity and credentials

### No long-lived AWS credentials exist outside AWS

There is no IAM user with access keys anywhere in this project. CI authenticates by **OpenID Connect federation**: GitHub issues a short-lived signed token describing the workflow run, and AWS exchanges it for temporary credentials. Nothing is stored in GitHub secrets, nothing needs rotating, and a token captured from a build log expires within the hour.

CloudTrail attributes the resulting API calls to the OIDC subject, so a call traces back to a repository and a ref rather than to an anonymous shared identity. See [ADR 0006](adr/0006-oidc-over-static-access-keys.md).

### Role separation

| Role | Principal | Permissions | Scope |
|---|---|---|---|
| `ecsTaskExecutionRole` | `ecs-tasks.amazonaws.com` | ECR pull, Secrets Manager, CloudWatch Logs | `secret:tenanthub/*` |
| `ecsTaskRole-tenanthub` | `ecs-tasks.amazonaws.com` | DynamoDB only | `table/tenanthub-*` |
| `github-actions-tenanthub` | GitHub OIDC provider | ECR push, task definition registration, service update | Account resources for those actions |

The execution and task roles separate **what the platform needs** from **what the application code needs**. The application's credentials cannot pull images, read secrets or write logs; the platform's credentials cannot read the database. Neither can perform the other's job, and a compromise of the running application yields DynamoDB access scoped to the `tenanthub-*` tables and nothing else.

The task role grants six DynamoDB actions, `PutItem`, `GetItem`, `Query`, `Scan`, `UpdateItem` and `DeleteItem`, on a resource pattern rather than `dynamodb:*` on `*`.

---

## The three conditions that are the real boundaries

Three places in this architecture grant access to a service principal or an external identity provider where **the security boundary is a condition attached to the grant, not the grant itself**. In each case the system behaves identically whether the condition is correct or absent, so correct behaviour is not evidence of correct configuration. These are the configurations worth auditing deliberately.

### 1. The OIDC trust policy's `sub` claim

GitHub's token carries a subject of the form `repo:<owner>/<repo>:ref:refs/heads/<branch>`. The condition on that claim is what prevents any other repository on GitHub from assuming the role. **A policy matching `repo:*`, or omitting the `sub` condition, is assumable by any GitHub Actions workflow in the world.** A trailing `:*` after the repository name is normal; a wildcard in the owner or repository position is not.

Verify at IAM → Roles → `github-actions-tenanthub` → Trust relationships.

### 2. The CloudFront bucket policy's `AWS:SourceArn`

The frontend bucket policy grants `s3:GetObject` to the `cloudfront.amazonaws.com` service principal. Without the `AWS:SourceArn` condition naming this specific distribution, **any CloudFront distribution in any AWS account** could be configured to read the bucket. See [ADR 0008](adr/0008-cloudfront-oac-over-oai.md).

Verify at S3 → the bucket → Permissions → Bucket policy.

### 3. The DynamoDB endpoint policy

Currently the **permissive default**, so endpoint-level access control adds nothing beyond what the task role already enforces. Scoping it to the `tenanthub-*` tables would provide a second enforcement point that holds even if an IAM policy is later loosened. Recorded as a gap in [ADR 0004](adr/0004-dynamodb-gateway-endpoint.md).

---

## Network

### Inbound

Nothing in the VPC accepts unsolicited inbound traffic from the internet except the load balancer.

- `tenanthub-alb-sg` accepts 80 and 443 from `0.0.0.0/0`.
- `tenanthub-app-sg` accepts port 3000 **only from `tenanthub-alb-sg`**, by security group reference rather than by CIDR range. The rule stays correct regardless of what addresses the ALB or the tasks hold.

The Fargate tasks run in the public subnets with public IP addresses, so **the security group chain is the only control between the internet and port 3000**. In a private-subnet deployment, routing would contain a misconfigured ingress rule; here it would be immediately exploitable. This is a genuine reduction in defence in depth and the reason the private-subnet migration is item 2.1 in `production-readiness.md`. See [ADR 0002](adr/0002-public-subnets-no-nat-gateway.md).

### Outbound

Egress to ECR, Paystack and CloudWatch Logs leaves through the Internet Gateway. **DynamoDB traffic does not**: it routes through the VPC Gateway Endpoint and stays on the AWS network.

### Ingress never touches the Internet Gateway

Route 53 resolves to CloudFront and API Gateway, both edge-facing managed services, and the ALB is itself edge-facing. No inbound request traverses the IGW; it carries outbound task egress only.

---

## Data protection

### At rest

| Store | Encryption |
|---|---|
| DynamoDB | Encrypted by default with an AWS-owned key |
| S3 frontend bucket | SSE-S3 by default |
| Secrets Manager | Always KMS-encrypted |
| ECR | Encrypted at rest by default |

No customer-managed KMS keys are in use. The OAC choice keeps the option open, because OAC supports SSE-KMS where the legacy OAI does not.

### In transit

**This is where the gaps are.**

| Leg | Encrypted |
|---|---|
| Browser → CloudFront | Yes, TLS with the ACM certificate |
| Browser → API Gateway | Yes, TLS terminated at the gateway |
| CloudFront → S3 | Yes, OAC signs requests over HTTPS |
| **API Gateway → ALB** | **No. The ALB has an HTTP:80 listener only** |
| ALB → Fargate task | No, plain HTTP on port 3000 inside the VPC |
| Task → DynamoDB | Yes, HTTPS via the gateway endpoint |
| Task → Paystack | Yes, HTTPS |

The API Gateway to ALB hop **crosses the public internet unencrypted**, carrying the same request bodies as the client-facing leg, including payment-related data. An issued ACM wildcard certificate for `*.ale.name.ng` exists in the account and is attached to CloudFront, not to any ALB listener. Adding an HTTPS:443 listener costs nothing and is the highest-priority security item in `production-readiness.md`.

### Backups

**None.** DynamoDB point-in-time recovery is not enabled, there is no deletion protection on the tables or the load balancer, and the S3 bucket has no versioning. At this data volume PITR would cost cents per month. This is on the gap list because no real data exists, not because the cost was weighed.

---

## Secrets

The Paystack secret key lives in **Secrets Manager** and is injected into the container through the task definition's `secrets` block. The plaintext never appears in the task definition, the repository, a log line or a terminal history; only the ARN does.

Resolution is performed by the **execution** role in the ECS agent before the container starts, which is why the task role holds no Secrets Manager permissions.

Non-secret configuration, the four table names plus region and port, is passed as plain environment variables. Table names are not sensitive, and knowing one grants nothing without IAM permissions on the table. See [ADR 0007](adr/0007-secrets-manager-vs-ssm-parameter-store.md).

**Two things to know about this arrangement.** Automatic rotation is supported by Secrets Manager and is **not configured**; the key is a test key and has never been rotated. And `ecs:DescribeTaskDefinition` is a read-only permission that exposes every value in the `environment` block, which is correct here because none are sensitive but is a property worth knowing before putting anything marginal there.

---

## Tenant isolation

TenantHub is multi-tenant, so this deserves its own treatment and an honest answer.

Three of the four DynamoDB tables are partitioned by `tenantId` and therefore carry tenant scoping in the key structure. **`tenanthub-tasks` is partitioned by `projectId`**, so nothing in the key schema prevents a task lookup crossing a tenant boundary if the application passes the wrong project identifier.

IAM does not close the gap either. The task role grants access to whole tables. DynamoDB supports fine-grained access control using `dynamodb:LeadingKeys`, which would allow per-tenant credential scoping, and it is not in use.

**Isolation is therefore a property of correct application logic rather than of enforced infrastructure.** For a portfolio build with no real tenants that is an acceptable position to document; for a system holding real tenant records it is not. The target design is item 1.3 in `production-readiness.md`.

---

## Supply chain

- Container images are built from a base image with **no vulnerability scanning**. ECR basic scanning on push is free and is not enabled.
- Dependencies are installed from `package-lock.json`, so builds are reproducible, but there is no automated dependency audit in the pipeline.
- The application repository is a **public fork**, which is what makes GitHub Actions minutes free and also means the workflow file and the infrastructure it describes are publicly readable. Nothing secret is in the repository, which is the property that makes this safe.

---

## What is not in place

Collected for a reader who wants the gaps without reading the whole document. Each is expanded in [`production-readiness.md`](production-readiness.md).

| Gap | Item |
|---|---|
| No HTTPS listener on the ALB | 1.1 |
| The ALB is internet-facing, so API Gateway's controls can be bypassed | 1.2 |
| Tenant isolation not enforced by key schema or IAM | 1.3 |
| DynamoDB endpoint policy is the permissive default | 1.4 |
| No WAF on CloudFront or API Gateway | 1.5 |
| No secret rotation configured | 1.6 |
| No container image scanning | 1.7 |
| No backups, PITR, deletion protection or bucket versioning | 2.4 |
| No CloudWatch alarms of any kind | 3.1 |
| No access logging on CloudFront or the ALB | 3.1 |

---

## Audit checklist

For a periodic review, or before showing this environment to anyone:

```bash
# Trust policy on the CI role: confirm the sub condition is scoped to the repository
aws iam get-role --role-name github-actions-tenanthub \
  --query 'Role.AssumeRolePolicyDocument'

# Task role: confirm it reaches DynamoDB only
aws iam list-role-policies --role-name ecsTaskRole-tenanthub
aws iam get-role-policy --role-name ecsTaskRole-tenanthub \
  --policy-name DynamoDBAccess

# Frontend bucket: confirm public access is blocked and the policy is conditioned
aws s3api get-public-access-block --bucket $FRONTEND_BUCKET
aws s3api get-bucket-policy --bucket $FRONTEND_BUCKET

# Security groups: confirm the app group accepts 3000 only from the ALB group
aws ec2 describe-security-groups --group-ids $APP_SG_ID \
  --query 'SecurityGroups[0].IpPermissions'

# Confirm no IAM users with access keys exist
aws iam list-users --query 'Users[].UserName'
```

The last one matters most. The value of the OIDC design is that the answer stays empty, and the only way that changes is somebody creating a user for convenience.
