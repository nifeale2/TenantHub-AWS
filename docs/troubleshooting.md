# Troubleshooting

Symptoms, causes and fixes for problems encountered while building and operating this deployment. Most of these were hit for real; the service quirks in particular are recorded because they cost time to work out the first time.

Organised by where the symptom appears.

---

## Tasks

### Tasks start and immediately stop

The service event stream, not the application logs, carries the reason. A task that fails before the container runs never writes an application log line, so looking in CloudWatch first wastes time.

```bash
aws ecs describe-services \
  --cluster tenanthub-cluster \
  --services tenanthub-api \
  --query 'services[0].events[0:5].message'

# Stopped reason for a specific task
aws ecs describe-tasks \
  --cluster tenanthub-cluster \
  --tasks <task-arn> \
  --query 'tasks[0].{Stopped:stoppedReason,Containers:containers[].reason}'
```

| Stopped reason contains | Cause | Fix |
|---|---|---|
| `ResourceInitializationError` … `secretsmanager` | The execution role cannot read the Paystack secret | Confirm the `SecretsManagerAccess` inline policy on `ecsTaskExecutionRole` covers `secret:tenanthub/*` |
| `CannotPullContainerError` | The task cannot reach ECR | The tasks need outbound internet. Confirm `assignPublicIp=ENABLED` and that the subnet's route table has `0.0.0.0/0` to the IGW |
| `ResourceInitializationError` … `logs` | The execution role cannot write to CloudWatch Logs, or the log group does not exist | Confirm `AmazonECSTaskExecutionRolePolicy` is attached and `/ecs/tenanthub-api` exists |
| `Essential container in task exited` | The application itself crashed | Now the application logs are the right place to look |

The distinction worth internalising: **the execution role's failures happen before your code runs, the task role's failures happen inside it.** Secret resolution and image pull are execution role; a DynamoDB `AccessDeniedException` in the logs is task role.

### Task is running but unhealthy in the target group

```bash
aws elbv2 describe-target-health \
  --target-group-arn $TARGET_GROUP_ARN \
  --query 'TargetHealthDescriptions[].{Target:Target.Id,State:TargetHealth.State,Reason:TargetHealth.Reason}'
```

| Reason | Cause |
|---|---|
| `Target.Timeout` | The security group is blocking the health check. `tenanthub-app-sg` must allow port 3000 **from `tenanthub-alb-sg`**, by security group reference |
| `Target.ResponseCodeMismatch` | `/health` is returning something other than 200 |
| `Target.FailedHealthChecks` | The application is listening on a different port than the target group expects |
| `Target.NotRegistered` | Target group type mismatch, see below |

### Targets never register at all

Fargate registers task ENI IP addresses, not instance IDs. A target group of type `instance` will never receive a Fargate target. The target group must be type **`ip`**.

This is not changeable in place. A new target group is required and the listener must be repointed, which is exactly what happened when this deployment moved from EC2 to Fargate. See [ADR 0001](adr/0001-ecs-fargate-over-ec2.md).

```bash
aws elbv2 describe-target-groups \
  --target-group-arns $TARGET_GROUP_ARN \
  --query 'TargetGroups[0].TargetType'
```

---

## API

### API Gateway returns errors while the ALB works fine

**The most likely problem after any spinup.** The API Gateway `HTTP_PROXY` integration URI embeds the ALB's DNS name, and the ALB is recreated with a new name every session. Until the integration is repointed, the gateway proxies to a host that no longer exists.

Diagnosis: `curl http://$ALB_DNS/health` succeeds and `curl https://api.ale.name.ng/health` does not.

```bash
cd ~/TenantHub-AWS/scripts
./update-apigw-integration.sh
```

Two things must happen and the second is easy to forget: the integration URI changes, **and the stage must be redeployed**. API Gateway serves the deployed snapshot of the configuration, so an updated integration that has not been deployed to `prod` changes nothing.

```bash
aws apigateway create-deployment \
  --rest-api-id $API_ID \
  --stage-name prod
```

### 503 from the ALB

No healthy targets. Either the service is scaled to 0, or tasks are failing their health checks. Check the running count first, then target health. If the service was just scaled up, allow 60 to 90 seconds.

### 504 from API Gateway

The integration timed out. REST API integrations have a hard 29 second ceiling. Either the application is genuinely slow on that path, or the ALB is reachable but the targets behind it are not responding.

### Browser requests fail with a mixed content error

The frontend is served over HTTPS by CloudFront. Any request it makes to a plain `http://` URL is blocked by the browser. The API must be addressed as `https://api.ale.name.ng`, which works because API Gateway terminates TLS. Addressing the ALB directly over HTTP from the frontend will not work, and the ALB has no HTTPS listener to fall back to. See [`production-readiness.md`](production-readiness.md) item 1.1.

---

## Frontend

### CloudFront returns 403 "The request could not be satisfied. Bad request."

Note that this page is **generated by CloudFront** and carries a request ID, which means the request reached CloudFront and CloudFront refused it. Two distinct causes, distinguishable by the wording:

**"Bad request"** usually means the hostname is not an alternate domain name on any distribution. CloudFront only serves a `Host` header listed in a distribution's CNAMEs. Check CloudFront → the distribution → General → Settings → Edit → **Alternate domain names (CNAMEs)**, and confirm the hostname is present. A Route 53 record pointing at the distribution is not sufficient on its own; both sides are required.

**"Access denied"** or an S3-style error usually means the OAC bucket policy is wrong. Confirm the bucket policy grants `s3:GetObject` to the `cloudfront.amazonaws.com` service principal with an `AWS:SourceArn` condition naming this distribution. See [ADR 0008](adr/0008-cloudfront-oac-over-oai.md).

### A 403 on one path while others work

With OAC there is no `s3:ListBucket` grant, so a missing object returns 403 rather than 404. A mistyped path looks identical to a permissions problem. Confirm the object exists before suspecting the configuration:

```bash
aws s3 ls s3://$FRONTEND_BUCKET/
```

### The frontend serves an old version

CloudFront is serving cached objects. Uploading to S3 does not invalidate the cache.

```bash
aws cloudfront create-invalidation \
  --distribution-id $CLOUDFRONT_DISTRIBUTION_ID \
  --paths "/*"
```

### A certificate error on the custom domain

ACM certificates used by CloudFront **must be issued in `us-east-1`**, regardless of where anything else in the architecture lives. A certificate in another region will not attach to a distribution. This catches people whose working region is not `us-east-1`.

---

## CI/CD

### The workflow fails at "Configure AWS credentials"

The OIDC assume-role call was rejected. The error says the token's claims did not match a trust policy without naming which claim, which makes this harder to debug than a bad access key.

Check, in order:

1. The workflow has `permissions: id-token: write`. Without it GitHub issues no token at all.
2. The identity provider `token.actions.githubusercontent.com` exists in IAM.
3. The trust policy's `sub` condition matches the repository **and the ref**. A policy scoped to `repo:owner/repo:ref:refs/heads/main` rejects a pull request event, whose subject is `repo:owner/repo:pull_request`.
4. The `aud` condition is `sts.amazonaws.com`.

```bash
aws iam get-role \
  --role-name github-actions-tenanthub \
  --query 'Role.AssumeRolePolicyDocument'
```

While checking this, confirm the `sub` condition is not wildcarded in the owner or repository position. A trailing `:*` after the repository name is normal. A wildcard earlier in the string means any GitHub Actions workflow anywhere can assume the role. See [ADR 0006](adr/0006-oidc-over-static-access-keys.md).

### The build pushes but the service does not update

`UpdateService` with an unchanged task definition is a no-op. If the image tag did not change, ECS sees nothing to do.

```bash
aws ecs update-service \
  --cluster tenanthub-cluster \
  --service tenanthub-api \
  --force-new-deployment
```

Tagging images with the commit SHA rather than only `latest` avoids this entirely.

---

## Event path

### SNS rejects a topic policy with "InvalidParameter: Policy statement out of service scope"

SNS topic policies do not accept wildcard actions such as `SNS:*`. Actions must be enumerated explicitly. IAM identity policies accept wildcards without complaint, so the instinct carries over and fails. This is SNS-specific.

### The SQS queue receives SNS envelope JSON instead of the event payload

Raw message delivery is not enabled on the subscription. Without it, SNS wraps the payload in a notification envelope and every consumer has to unwrap it.

```bash
aws sns set-subscription-attributes \
  --subscription-arn <arn> \
  --attribute-name RawMessageDelivery \
  --attribute-value true
```

### The DLQ's own dead-letter queue setting shows "Disabled"

Expected, not a misconfiguration. That toggle reflects where a queue forwards **its own** failures, not whether it serves as another queue's DLQ. The main queue shows Enabled because it redrives to the DLQ; the DLQ shows Disabled because it redrives nowhere.

### A scheduled rule cannot be attached to the custom event bus

A hard AWS limit. EventBridge scheduled rules only work on the default bus. This is why `tenanthub-hourly-healthcheck` sits on the default bus while `tenanthub-payment-success` sits on `tenanthub-events`.

### Events publish successfully but nothing arrives

`FailedEntryCount: 0` only confirms EventBridge accepted the event, not that a rule matched it. A pattern mismatch is silent: the event is accepted and then matches nothing.

Check the rule's pattern against the event's `source` and `detail-type` exactly. Both are case-sensitive, and `DetailType` on the publishing side maps to `detail-type` in the pattern.

```bash
aws events describe-rule \
  --name tenanthub-payment-success \
  --event-bus-name tenanthub-events \
  --query 'EventPattern'
```

The rule's target also has no dead-letter queue configured, so an event that matches but cannot be delivered to SNS is lost without a trace.

---

## Environment and tooling

### Node or npm not found on the VM

Neither is pre-installed on the Ubuntu VM and both were added manually. Verify before running any `npm` command rather than diagnosing a confusing failure.

```bash
node --version && npm --version
```

### Resource identifiers are empty in a command

The resources file was not sourced in the current shell. It is not inherited by a new terminal.

```bash
source ~/tenanthub-resources.sh
echo $ALB_DNS
```

An unset variable in an AWS CLI command usually produces a confusing validation error rather than a clear one, because the flag receives an empty string rather than nothing.

### A teardown script fails partway

The scripts are imperative with no state file, so a partial failure leaves resources behind that nothing reconciles. Check for orphans manually, particularly a load balancer that survived its target group's deletion and is still billing.

```bash
aws elbv2 describe-load-balancers --query 'LoadBalancers[].LoadBalancerName'
aws elbv2 describe-target-groups --query 'TargetGroups[].TargetGroupName'
```

This failure mode is the clearest argument for infrastructure as code, recorded as item 3.2 in [`production-readiness.md`](production-readiness.md).
