# Deployment

How code reaches the running environment. For why the pipeline is built this way, see [ADR 0005](adr/0005-github-actions-over-codepipeline.md) and [ADR 0006](adr/0006-oidc-over-static-access-keys.md).

There are two deployment paths and they are not equivalent. The **API is deployed automatically** by GitHub Actions on every push to `main`. The **frontend is deployed manually**. That asymmetry is a known gap, recorded in [`production-readiness.md`](production-readiness.md).

---

## API deployment

### What happens on a push to `main`

The workflow `ci.yml` runs three jobs in sequence. A failure at any stage stops the ones after it.

| Job | Action |
|---|---|
| **Test** | Installs dependencies and runs the test suite. Gates everything downstream. |
| **Build and Push to ECR** | Authenticates to AWS by OIDC, logs in to ECR, builds the image, tags it with the commit SHA and `latest`, pushes both. |
| **Deploy to ECS** | Registers a new task definition revision pointing at the new image digest, then calls `UpdateService`. |

Authentication uses no stored credentials. The workflow requests `id-token: write`, GitHub issues a short-lived OIDC token, and `aws-actions/configure-aws-credentials` exchanges it for temporary credentials by assuming `github-actions-tenanthub`. Nothing long-lived exists in GitHub secrets.

### What ECS does next

`UpdateService` triggers a rolling deployment governed by the service's deployment configuration: `minimumHealthyPercent=100`, `maximumPercent=200`.

1. ECS starts tasks from the new revision while the old ones keep serving.
2. New tasks register with target group `tenanthub-tg-fargate` and must pass the health check on `/health`.
3. Once healthy, the old tasks are drained and stopped.

Because minimum healthy is 100%, capacity never dips. Because maximum is 200%, up to four tasks run briefly during a deploy.

**There is no automatic rollback.** A task that starts, passes its health check and then behaves incorrectly stays deployed. Recovery is the manual procedure below. Enabling the ECS deployment circuit breaker would fix this at no cost and is the top operability item in `production-readiness.md`.

### Verifying a deployment

```bash
source ~/tenanthub-resources.sh

# Deployment state and which revision is running
aws ecs describe-services \
  --cluster tenanthub-cluster \
  --services tenanthub-api \
  --query 'services[0].{Status:status,Running:runningCount,Desired:desiredCount,TaskDef:taskDefinition,Deployments:deployments[].{Status:status,Running:runningCount}}'

# Targets healthy behind the ALB
aws elbv2 describe-target-health \
  --target-group-arn $TARGET_GROUP_ARN \
  --query 'TargetHealthDescriptions[].{Target:Target.Id,State:TargetHealth.State}'

# End to end through the public entry point
curl -s https://api.ale.name.ng/health | jq
```

A healthy result shows `runningCount` equal to `desiredCount`, a single deployment in `PRIMARY` status, all targets `healthy`, and the health endpoint returning `{"status":"healthy","service":"tenanthub-api"}`.

### Manual deployment

Used when the pipeline is unavailable or when deploying a locally built image.

```bash
source ~/tenanthub-resources.sh

# Build and push
cd ~/TenantHub-App/api
aws ecr get-login-password --region $AWS_REGION \
  | docker login --username AWS --password-stdin \
      ${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com

docker build -t tenanthub-api .
docker tag tenanthub-api:latest ${ECR_REPO}:latest
docker push ${ECR_REPO}:latest

# Force the service to pull the new image under the same tag
aws ecs update-service \
  --cluster tenanthub-cluster \
  --service tenanthub-api \
  --force-new-deployment
```

`--force-new-deployment` is required when the image tag has not changed. Without it ECS sees an identical task definition and does nothing.

### Rollback

```bash
# List recent revisions, newest first
aws ecs list-task-definitions \
  --family-prefix tenanthub-api \
  --sort DESC \
  --max-items 5

# Point the service at a known good revision
aws ecs update-service \
  --cluster tenanthub-cluster \
  --service tenanthub-api \
  --task-definition tenanthub-api:2
```

Task definition revisions are immutable and are not deleted on deploy, so every previously deployed revision remains available as a rollback target. Note the revision number of a known good deployment before shipping anything risky.

---

## Frontend deployment

Manual. No pipeline exists.

```bash
source ~/tenanthub-resources.sh

aws s3 sync ~/TenantHub-App/frontend/ s3://$FRONTEND_BUCKET/ \
  --delete

aws cloudfront create-invalidation \
  --distribution-id $CLOUDFRONT_DISTRIBUTION_ID \
  --paths "/*"
```

The invalidation is not optional. Without it CloudFront continues serving cached objects from edge locations until they expire, and a visitor sees the previous version. Invalidations take a few minutes to propagate and the first 1,000 paths per month are free.

`--delete` removes objects from the bucket that no longer exist locally. Omit it if the bucket holds anything not tracked in the repository.

---

## Configuration changes

Configuration lives in the task definition, so changing any of it means a new revision and a service update. See [ADR 0007](adr/0007-secrets-manager-vs-ssm-parameter-store.md).

**Changing a non-secret value** (a table name, the port): edit the `environment` block in the task definition JSON, register a new revision, update the service.

**Changing the Paystack key**: update the secret value in Secrets Manager, then force a new deployment. The task definition references the secret by ARN without a version stage suffix, so it resolves the current value at task start. Running tasks keep the old value until they are replaced, because resolution happens once at startup.

```bash
aws secretsmanager put-secret-value \
  --secret-id tenanthub/paystack-secret-key \
  --secret-string "sk_test_NEW_KEY_HERE"

aws ecs update-service \
  --cluster tenanthub-cluster \
  --service tenanthub-api \
  --force-new-deployment
```

---

## Deploying after a spinup

A deployment immediately following an environment rebuild has an extra dependency. The ALB is recreated with a new DNS name, so the API Gateway integration must be repointed before the API is reachable through `api.ale.name.ng`. The full sequence is in [`runbook.md`](runbook.md); the short version is that `update-apigw-integration.sh` must run and the `prod` stage must be redeployed, or the gateway proxies to a host that no longer exists.
