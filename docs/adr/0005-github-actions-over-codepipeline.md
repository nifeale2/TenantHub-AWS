# ADR 0005: Use GitHub Actions for CI/CD instead of CodePipeline and CodeBuild

**Status:** Accepted
**Date:** 2026-10-10 (recorded retrospectively against the as-built deployment)
**Related:** Diagram 4 (CI/CD pipeline), ADR 0001 (Fargate over EC2), ADR 0006 (OIDC over static access keys)

## Context

The deployment needs an automated path from a commit on `main` to a running task on ECS: build the Docker image, push it to ECR, register a new task definition revision, and update the service.

The decisive constraint is where the source already lives. The application repository is a fork of an upstream GitHub repository, so GitHub is the origin, the place pull requests happen, and the only copy of the history that matters. Any pipeline has to treat GitHub as the source of truth rather than relocating it.

That rules out the native AWS source stage, and it was discovered by running into it rather than by reading about it. Attempting to create the CodeCommit repository failed: **CodeCommit has been closed to new AWS customers since July 2024**, so it is not available to this account at all. A CodeCommit-sourced pipeline is not an option to weigh; it is an option that does not exist. Mirroring the fork into CodeCommit would not have worked either, and even if it had, a mirror means two repositories to keep in step and a fork that no longer tracks upstream cleanly.

With the native source stage unavailable, GitHub Actions was selected after reviewing how container deployments to ECS are commonly built outside AWS-native toolchains, where it is the prevailing approach. Learning the tool that is most widely used was a deliberate secondary consideration alongside the technical fit.

Cost is not the deciding factor here, and it is worth saying so rather than reaching for it out of habit. CodePipeline includes one free active V1 pipeline per month, and CodeBuild's free tier covers a workload of this size. The AWS-native path would have been close to free. The decision rests on source topology and on how many moving parts each option requires.

## Decision

Use **GitHub Actions** as the CI/CD system, with a workflow on `main` that:

1. Assumes the `github-actions-tenanthub` IAM role via OIDC (see ADR 0006).
2. Builds the Docker image and pushes it to ECR.
3. Registers a new task definition revision pointing at the new image.
4. Calls `UpdateService` on the ECS service, letting ECS perform the rolling deploy configured in ADR 0001.

Deployment is driven entirely from the repository. No AWS-side pipeline resource exists, so there is no CodePipeline, no CodeBuild project, no artifact bucket and no CodeStar connection.

## Alternatives Considered

### CodeCommit, CodeBuild and CodePipeline

The fully native path: a CodeCommit repository as source, a CodeBuild project producing the image, and CodePipeline orchestrating the stages with an ECS deploy action consuming `imagedefinitions.json`.

Rejected because CodeCommit is unavailable to accounts created after July 2024, which includes this one. The source stage has no implementation. Everything downstream of it is moot.

### CodePipeline with GitHub as source via CodeStar Connections

The version that survives CodeCommit's closure. CodePipeline can source from GitHub through a CodeStar Connections connection, keeping the repository where it is while running build and deploy stages in AWS.

Rejected on the number of moving parts it requires for no functional gain. This path needs a CodeStar connection authorised against the GitHub account, a CodeBuild project with its own `buildspec.yml` and service role, an S3 artifact bucket, a CodePipeline service role with permissions spanning S3, CodeBuild, ECS and `iam:PassRole`, and the pipeline definition itself. That is five AWS resources plus three IAM roles to produce the same outcome as one workflow file. It also splits the pipeline definition across two places: the trigger and source live in a CodeStar connection and a pipeline JSON, while the build instructions live in `buildspec.yml` in the repository. Keeping the whole pipeline in version control next to the code it builds is the simpler arrangement.

### Manual deployment

Build locally, `docker push`, then register a task definition revision and update the service by hand.

Rejected because it was already how the early stages of the build worked, and the repetition is what motivated automating it. It also makes the deployment process undocumented by nature: the steps live in an operator's shell history rather than in a file anyone can read.

## Consequences

### Positive

- **The pipeline is version controlled with the code.** The workflow file sits in the repository, changes through pull requests, and its history is the deployment's history. A reader can see how deployment works by reading one file.
- **No AWS-side CI/CD resources to provision, tear down or pay for.** This matters more than it sounds given the teardown pattern in ADR 0011: there is no pipeline resource that persists between sessions and no artifact bucket accumulating objects.
- **No long-lived AWS credentials anywhere.** The workflow authenticates by OIDC, which is the subject of ADR 0006 and would have been available on the CodePipeline path only by not needing credentials at all.
- **It matches how the repository already works.** Pull requests, branches and the fork relationship with upstream all stay on GitHub, and CI runs where the code review happens.

### Negative

- **CI now depends on a provider outside AWS.** A GitHub Actions outage stops deployment even when AWS is entirely healthy. The AWS-native path would have kept the whole pipeline inside one provider's failure domain.
- **The IAM trust relationship is the security boundary, and it is subtle.** Granting a role to an external OIDC provider is a more delicate configuration than granting it to a CodePipeline service principal, and a mistake in it is exploitable from outside the account. ADR 0006 covers this in detail because it is the real cost of this decision.
- **No blue/green deployment.** The native path offered CodeDeploy's ECS blue/green support, with a separate target group, traffic shifting and automatic rollback on alarm. The GitHub Actions workflow calls `UpdateService` and gets ECS's rolling deploy, which has no automatic rollback: a task that passes its health check but behaves incorrectly stays deployed. This is the clearest capability given up, and it is the honest answer to "why not CodeDeploy".
- **Minutes are free only while the repository is public.** GitHub Actions bills private repositories against a monthly minute allowance. The economics of this choice depend on a repository visibility setting rather than on anything architectural.
- **The deployment path and the application repository are coupled.** Because the workflow lives in the fork, pulling upstream changes can touch CI configuration. On the CodePipeline path, the pipeline definition would have sat outside the repository and been unaffected by upstream merges.

## Sources

- CodeCommit closure to new customers: [AWS quietly freezes CodeCommit, now closed to new customers](https://devclass.com/2024/07/31/aws-quietly-freezes-codecommit-now-closed-to-new-customers-also-breaking-its-control-tower-templates), [AWS discontinues Git hosting service CodeCommit](https://thenewstack.io/aws-discontinues-git-hosting-service-codecommit/)
- CodePipeline pricing and free tier: [AWS CodePipeline pricing](https://aws.amazon.com/codepipeline/pricing)
