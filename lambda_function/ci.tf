terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.0"
    }
    null = {
      source  = "hashicorp/null"
      version = "3.2.3"
    }
  }
}
data "aws_region" "current" {}
data "aws_caller_identity" "current" {}

resource "aws_iam_role" "codebuild" {
  count = var.github_url != "" && !var.direct_build ? 1 : 0

  name = "codebuild_${var.function_name}"

  assume_role_policy = <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {
        "Service": "codebuild.amazonaws.com"
      },
      "Action": "sts:AssumeRole"
    }
  ]
}
EOF
}

resource "aws_iam_role_policy" "codebuild" {
  count  = var.github_url != "" && !var.direct_build ? 1 : 0
  role   = aws_iam_role.codebuild[0].name
  policy = data.aws_iam_policy_document.policy.json
}

data "aws_iam_policy_document" "policy" {
  statement {
    effect    = "Allow"
    resources = ["*"]
    actions = [
      "logs:CreateLogGroup",
      "logs:CreateLogStream",
    "logs:PutLogEvents"]
  }
  statement {
    effect = "Allow"
    resources = [
    aws_lambda_function.lambda.arn]
    actions = [
      "lambda:UpdateFunctionCode",
      "lambda:ListVersionsByFunction",
      "lambda:UpdateAlias"
    ]
  }
  dynamic "statement" {
    for_each = var.codebuild_can_run_integration_test ? ["allow_invoke"] : []
    content {
      effect    = "Allow"
      resources = [aws_lambda_function.lambda.arn]
      actions   = ["lambda:InvokeFunction", "lambda:GetFunctionConfiguration"]
    }
  }
  dynamic "statement" {
    for_each = var.use_docker ? ["allow_ecr"] : []
    content {
      effect    = "Allow"
      resources = ["*"]
      actions = [
        "ecr:BatchCheckLayerAvailability",
        "ecr:CompleteLayerUpload",
        "ecr:GetAuthorizationToken",
        "ecr:InitiateLayerUpload",
        "ecr:PutImage",
        "ecr:UploadLayerPart",
        "ecr:Get*",
        "ecr:Describe*",
        "ecr:List*",
      ]
    }
  }
  dynamic "statement" {
    for_each = var.use_docker ? ["allow_docker_secrets"] : []
    content {
      effect = "Allow"
      actions = [
        "ssm:GetParameter*"
      ]
      resources = ["arn:aws:ssm:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:parameter${substr(var.github_token_path, 0, 1) == "/" ? "" : "/"}${var.github_token_path}"]
    }
  }

}

resource "aws_codebuild_project" "lambda" {
  count = var.github_url != "" && !var.direct_build ? 1 : 0

  name          = var.function_name
  build_timeout = var.build_timeout
  service_role  = aws_iam_role.codebuild[0].arn

  artifacts {
    type = "NO_ARTIFACTS"
  }

  environment {
    compute_type                = "BUILD_GENERAL1_SMALL"
    image                       = var.codebuild_image
    type                        = "LINUX_CONTAINER"
    image_pull_credentials_type = "CODEBUILD"
    environment_variable {
      name  = "run_integration_test"
      value = var.codebuild_can_run_integration_test
    }
    environment_variable {
      name  = "lambda_function_name"
      value = var.function_name
    }
  }

  source {
    type            = "GITHUB"
    location        = var.github_url
    git_clone_depth = 1
    buildspec       = var.use_docker ? templatefile("${path.module}/docker_buildspec.yml", { gh_token = var.github_token_path, docker_build_dir = var.docker_build_dir, base_image_dockerfile = var.base_image_dockerfile, base_image_tag = var.base_image_tag }) : "buildspec.yml"
  }
}

resource "aws_codebuild_webhook" "lambda" {
  count = var.github_url != "" && !var.direct_build && var.create_webhook ? 1 : 0

  project_name = aws_codebuild_project.lambda[0].name

  filter_group {
    filter {
      type    = "EVENT"
      pattern = "PUSH"
    }

    filter {
      type    = "HEAD_REF"
      pattern = var.git_branch
    }
  }
}

resource "aws_ecr_repository" "lambda_ecr_repo" {
  count        = var.use_docker ? 1 : 0
  name         = var.function_name
  force_delete = true
}


resource "null_resource" "push_docker_image" {
  count = var.use_docker && !var.direct_build ? 1 : 0
  provisioner "local-exec" {
    command = <<EOF
    aws ecr get-login-password --region ${data.aws_region.current.region} | docker login --username AWS --password-stdin ${aws_ecr_repository.lambda_ecr_repo[0].repository_url}
    docker pull public.ecr.aws/lambda/python:3.12
    docker tag public.ecr.aws/lambda/python:3.12 ${aws_ecr_repository.lambda_ecr_repo[0].repository_url}
    docker push ${aws_ecr_repository.lambda_ecr_repo[0].repository_url}
EOF
  }
}


locals {
  direct_docker_build = var.use_docker && var.direct_build && var.github_url != ""
}

resource "null_resource" "docker_build" {
  count = local.direct_docker_build ? 1 : 0

  triggers = {
    commit_sha = var.git_commit_sha
  }

  provisioner "local-exec" {
    command = templatefile("${path.module}/docker_build.sh.tpl", {
      github_token_path     = var.github_token_path
      git_host              = replace(var.github_url, "https://", "")
      git_commit_sha        = var.git_commit_sha
      ecr_repo_url          = aws_ecr_repository.lambda_ecr_repo[0].repository_url
      ecr_repo_name         = aws_ecr_repository.lambda_ecr_repo[0].name
      docker_build_dir      = var.docker_build_dir
      extra_build_args      = join(" ", [for k, v in var.docker_build_args : "--build-arg ${k}=${v}"])
      aws_region            = data.aws_region.current.region
      base_image_dockerfile = var.base_image_dockerfile
      base_image_tag        = var.base_image_tag
    })
    interpreter = ["/bin/bash", "-c"]
  }

  depends_on = [aws_ecr_repository.lambda_ecr_repo]
}

# OpenTofu records docker_build as created before its provisioner runs, and taints it
# only if the provisioner returns an error. An apply killed mid-build therefore leaves
# state claiming a build whose image was never pushed, and nothing rebuilds it (AI-4727).
# With no pending docker_build change this is read at plan time and fails the plan when
# the tag is missing; during a real build it waits for docker_build and is read at apply.
data "aws_ecr_image" "built" {
  count           = local.direct_docker_build ? 1 : 0
  repository_name = aws_ecr_repository.lambda_ecr_repo[0].name
  image_tag       = var.git_commit_sha

  depends_on = [null_resource.docker_build]
}
