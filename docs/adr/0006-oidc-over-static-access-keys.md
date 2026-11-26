# ADR 0006: Authenticate GitHub Actions to AWS with OIDC instead of static access keys

**Status:** Accepted
**Date:** 2026-10-10 (recorded retrospectively against the as-built deployment)
**Related:** Diagram 4 (CI/CD pipeline), ADR 0005 (GitHub Actions over CodePipeline)

## Context

The GitHub Actions workflow from ADR 0005 needs AWS permissions to push to ECR, register a task definition revision and update the ECS service. Those permissions have to reach a runner that AWS does not own, does not manage and cannot place inside its own trust boundary.

The conventional approach is an IAM user with an access key pair, stored as GitHub repository secrets. It works immediately and it is what most tutorials still show.

It also creates a credential with three properties that are difficult to live with. It does not expire, so it is valid until someone remembers to revoke it. It exists in at least two places, in IAM and in GitHub's secret store, and probably in a third if whoever created it kept a copy. And its use is almost impossible to attribute: CloudTrail records the IAM user, not which workflow run or which commit triggered the call, so an unexpected API call cannot be traced to a specific deployment.

OpenID Connect federation removes the stored credential entirely. GitHub signs a short-lived JSON Web Token describing the workflow run, and AWS exchanges that token for temporary credentials if the token's claims match an IAM role's trust policy. Nothing long-lived is stored on either side.

## Decision

Register **GitHub's OIDC provider** (`token.actions.githubusercontent.com`) as an IAM identity provider in the account, and create the role **`github-actions-tenanthub`** with a trust policy that:

- accepts `sts:AssumeRoleWithWebIdentity` from that provider,
- requires the `aud` claim to equal `sts.amazonaws.com`,
- and constrains the `sub` claim to this repository.

The workflow requests `id-token: write` permission, and the `aws-actions/configure-aws-credentials` action exchanges the token for temporary credentials scoped to the role. No AWS access key exists in GitHub secrets.

The `sub` claim constraint is the whole of the security boundary and deserves stating plainly. The token GitHub issues carries a subject of the form `repo:<owner>/<repo>:ref:refs/heads/<branch>` or `repo:<owner>/<repo>:pull_request`. The trust policy's condition on that claim is what prevents any other repository on GitHub from assuming this role. There is no network boundary, no shared secret and no second factor behind it. **A trust policy that matches `repo:*` or omits the `sub` condition entirely is assumable by any GitHub Actions workflow in the world.** This is the single configuration in the account where a wildcard in the wrong place converts a hardened design into an open door.

## Alternatives Considered

### IAM user with long-lived access keys in GitHub secrets

Immediate to set up and works in any CI system without provider-specific support.

Rejected on the three properties described above: the credential does not expire, it is copied into a second system, and CloudTrail cannot attribute its use to a workflow run. For a public repository the exposure case is also worse than it first appears, since a workflow misconfiguration that echoes an environment variable into a build log publishes the key to anyone reading the run output. A short-lived token leaked the same way expires within the hour.

### IAM user with keys rotated on a schedule

The mitigation usually offered for the above: keep the access key pair but rotate it periodically, manually or with an automated job.

Rejected because it adds recurring operational work to make a credential slightly less dangerous without changing any of its properties. Between rotations the key is still long-lived, still duplicated and still unattributable. Rotation reduces the window; federation removes the credential.

## Consequences

### Positive

- **No AWS credential is stored outside AWS.** There is no key in GitHub secrets to leak, rotate, inventory or revoke, and no copy sitting in a password manager or a terminal history.
- **Credentials expire on their own.** The temporary credentials live for the duration of the job. A token captured from a log or an intercepted run is useless shortly afterwards.
- **CloudTrail attributes calls to a workflow.** The assumed-role session carries the OIDC subject, so an API call traces back to a repository and a ref rather than to an anonymous IAM user shared by every run.
- **Permissions are scoped in one place.** The role carries both the trust policy (who may assume it) and the permission policy (what it may then do), which are reviewable together.

### Negative

- **The trust policy is a sharp edge with no safety net.** A `StringLike` condition with a careless wildcard, or a missing `sub` condition, is silently exploitable from outside the account and produces no error, no alarm and no visible symptom. The deployment works identically whether the policy is tight or wide open. This is a strictly more dangerous failure mode than a leaked access key, because a leaked key is at least something you can notice is missing.
- **It is GitHub-specific configuration.** The provider registration and the subject format are tied to GitHub Actions. Moving CI to another system means a new identity provider and a new trust policy, where an access key pair would have transferred unchanged.
- **Debugging failures is harder than debugging a bad key.** A rejected assume-role call reports that the token's claims did not match a trust policy, without indicating which claim or how it differed. The first setup of this is reliably more frustrating than pasting in a key pair.
- **It depends on GitHub's OIDC issuer being reachable.** Another external dependency in the deployment path, alongside the one ADR 0005 already introduced.
- **The role's permission policy was not audited for least privilege as part of this decision.** OIDC solves how the workflow proves who it is. It says nothing about whether the permissions it then receives are minimal, and that is a separate question this ADR does not answer.
