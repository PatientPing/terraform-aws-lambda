# terraform-aws-lambda
This repo contains Terraform modules to manage Lamdbas:

| Directory          | Module Description                                 |
| ------------------ | -------------------------------------------------- |
| lambda_function/   | Lambda Function and IAM, Trigger, and CI resources |
| lambda_layer/      | Lambda Layer and CI resources                      |

These modules are primarily designed to deploy Lambda functions and layers with _placeholder_ code and then use an
external CI/CD process to manage the function and layer code independently of Terraform. It is also possible to point
the CI/CD process to a specific feature branch using the git_branch variable. By default, this value is set to *master*.

You can optionally provide a GitHub repo containing your function or layer code and the modules will create a simple
CodeBuild job to deploy it.

## Arguments

### Common

| argument                  | Description                                                               | Default      |
| ------------------------- | --------------------------------------------------------------------------| ------------ |
| github_url                | GitHub URL of function or layer code.  Enables CodeBuild.  Assumes buildspec.yml at root of repo.  Requires github_token_path | "" |
| github_token_path         | Path to the GitHub token in AWS SSM Parameter Store (used to clone the repo for Docker builds).                                   | "/cloudeng/infra/github/token" |
| codebuild_credential_arn  | AWS Codebuild source credential for accessing github                      | ""           |
| build_timeout             | Codebuild Timeout in minutes.                                             | "60"           |
| use_docker                | Build the function as a container image rather than a zip package.        | false        |
| direct_build              | Enable Terraform-native Docker build during `apply` (Mode A): the module clones the repo, checks out `git_commit_sha`, and runs `docker build` locally. When false, the existing CodeBuild pattern is used (Mode B). Both paths honor `docker_build_dir`. In Mode A the function's `image_uri` is pinned to the digest of `<repo>:<git_commit_sha>`. If state records a build whose image is not in ECR (for example, the apply was killed mid-build), `plan` fails with `reading ECR Images: couldn't find resource`. To recover, taint `null_resource.docker_build[0]` for that module. | false |
| git_commit_sha            | The git commit SHA to build. Required when `direct_build = true` and `github_url` is set.                                         | ""           |
| docker_build_dir          | Path within the cloned repo used as the Docker build context (Dockerfile location), e.g. `lambdas/<group>/<name>` for monorepo-sourced lambdas. Honored by both build paths: the direct build (`direct_build = true`) and the CodeBuild path (`use_docker`, `direct_build = false`). Must be non-empty. | "." (repo root) |
| docker_build_args         | Additional `--build-arg` values to pass to `docker build`, as a map.      | {}           |

### lambda_function
Many of the module arguments map directly to the [aws_lambda_function](https://www.terraform.io/docs/providers/aws/r/lambda_function.html) resource arguments:
* function_name 
* git_branch
* filename
* description
* runtime
* handler
* timeout
* layers
* memory_size
* environment_variables
* tags
* vpc_config
* reserved_concurrent_executions
* publish

Additional arguments:

| argument                  | Description                                                               | Default      |
| ------------------------- | --------------------------------------------------------------------------| ------------ |
| create_empty_function     | Create an empty lambda function without the actual code if set to true    | True         |
| ephemeral_storage         | Size of the function's `/tmp` ephemeral storage in MB (512–10240).        | 512          |
| log_group_name            | Name of the CloudWatch log group to create for the function. If unset, the default `/aws/lambda/<function name>` is used. | "" |
| log_retention_in_days     | Retention for the function's log group, in days. `0` means never expire.  | 0            |
| log_skip_destroy          | Retain the log group when the function is destroyed.                      | true         |
| log_tags                  | Tags to apply to the function's log group.                                | {}           |
| ship_logs_to_sumo         | If true, create a subscription filter to send the function's logs to Sumo Logic. | false |
| policies                  | List of statement policies to add to module-manageg Lambda IAM role role. | []           |
| permissions               | map of external resources which can invoke the lambda function            | { enabled = false } |

### lambda_layer
Many of the module arguments map directly to the [aws_lambda_layer_version](https://www.terraform.io/docs/providers/aws/r/lambda_layer_version.html) resource arguments:
* layer_name
* filename
* description
* runtime


Additional arguments:

| argument                  | Description                                                               | Default      |
| ------------------------- | --------------------------------------------------------------------------| ------------ |
| create_empty_layer        | Create an empty lambda layer without the actual code if set to true       | True         |
| codebuild_image           | Specify Codebuild's [image](https://docs.aws.amazon.com/codebuild/latest/userguide/build-env-ref-available.html) | "aws/codebuild/standard:7.0" |
| privileged_mode           | Run the docker container with [privilege](https://docs.docker.com/engine/reference/run/#runtime-privilege-and-linux-capabilities)               | False         |
| codebuild_can_run_integration_test | Specifies whether or not codebuild job can invoke lambda function and is passed through to the job as an env variable (run_integration_test) | False

# CodeBuild

This module will optionally create a CodeBuild job and trigger webhook to deploy your Lambda function or layer from a
GitHub repository.

To enable creation of a CodeBuild job you must:
    * Supply the github_url module argument
    * Import a GitHub credential using [awscli](https://docs.aws.amazon.com/cli/latest/reference/codebuild/import-source-credentials.html)
    or [Terraform](https://www.terraform.io/docs/providers/aws/r/codebuild_source_credential.html).
    This credential must have admin access to your repository to create the webhook.

---
  > **_NOTE:_**  At the time of this writing, [each AWS account is limited to one GitHub CodeBuild credential](https://forums.aws.amazon.com/thread.jspa?threadID=308688&tstart=0).
  >
  > The module will try to construct the ARN of the CodeBuild credential as arn:aws:codebuild:<REGION_ID>:<ACCOUNT_ID>:token/github.  You can optionally override this using the module's codebuild_credential_arn argument.
---

# Function Event trigger arguments

## SNS topic trigger
* **sns_topic_subscription** (Optional) (map) - The SNS topic ARN which trigger the lambda function`

## Cron schedule
* **trigger_schedule** (Optional) (map) - Configures the lambda function to trigger on a schedule. Properties
    * enabled (bool) - true | false
    * schedule_expression (string) - AWS schedule expressions rule: https://docs.aws.amazon.com/AmazonCloudWatch/latest/events/ScheduledEvents.html . Examples
        * rate(5 minutes)
        * rate(1 hour)
        * rate(1 day)


## S3 bucket trigger

In addition to the trigger, make sure you 
 * Add sufficient permissions to the lambda role to interact with s3 (E.g s3:GetObject)
 * Add the source resource has permissions to invoke the lambda (see **permissions** argument)

* **bucket_trigger** - (Optional) (map) - Configures the lambda function to trigger on s3 bucket ObjectCreated events:
    * enabled (bool) - true | false
    * bucket (string) - The bucket name only (Not the full bucket arn!)
    * filter_prefix (string) - Only trigger for objects with this prefix (must be "" if no filter)
    * filter_suffix (string) - Only trigger for objects with this suffix (must be "" if no filter)


## SQS trigger

Ensure you add the following permissions to the lambda role
* sqs:ReceiveMessage
* sqs:DeleteMessage
* sqs:GetQueueAttributes

* **source_mappings** - (Optional) (list) - A list of maps to configured the lambda function to trigger on sqs events. Maps to resource aws_lambda_event_source_mapping. Has the following properties
  * enabled (bool) - true | false
  * event_source_arn (string) - arn of the event source
  * batch_size (int) - The largest number of records that Lambda will retrieve from your event source at the time of invocation



[]: https://www.terraform.io/docs/providers/aws/r/lambda_function.html

## Codebuild and Integration Testing

If invoking this module within an environment where Integration testing makes sense as part of CI, by setting the "codebuild_can_run_integration_test" argument to true
 * The codebuild job that accompanies lambda ci is now able to invoke the lambda function
 * The codebuild job will know if it's appropriate to perform integration testing in the environment it's running in according to env variable "run_integration_test"

For an example implementation of a lambda-codebuild job setup to conditionally run integration tests see this buildspec.yml excerpt:

    if [ "$run_integration_test" = true ]; then
          aws lambda wait function-updated --function-name $lambda_name;
          aws lambda invoke --function-name $lambda_name --payload file://tests/testEvent.json response.json | jq -e 'has("FunctionError")|not';
    fi

## Codebuild and Unit Testing

If invoking this module within an environment where unit testing makes sense, by setting the `create_codebuild_to_run_unit_test` argument to true
* A new codebuild job, its associated webhooks, and the necessary resources will be created to run unit tests
* This new codebuild can be created for both lambda functions and layers
* This codebuild job gets triggered automatically by certain events in lambda functions and layers github repo, such as a pull request or pull request update
* The details on this codebuild job can be found in the `unit_test_trigger.tf` file in the lambda_function and lambda_layer directories
* Following things need to be done for proper setup:
  * Need to make sure that create_codebuild_to_run_unit_test is set to true in the lambda_function or lambda_layer module
  * To trigger this codebuild, you need to add buildspec-tests.yml in the branch you are creating the PR from
  * You can make use of git_base_ref_for_unit_test if you have a different base branch for unit tests
