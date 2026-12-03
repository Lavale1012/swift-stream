# Public Application Load Balancer in front of the API (server/).
#
# Request path: browser -> CloudFront (/api/*) -> this ALB -> API tasks in
# the private subnets. CloudFront terminates HTTPS with its default
# *.cloudfront.net certificate. The ALB has no certificate of its own (ACM
# only issues them for a domain you own), so CloudFront reaches it over
# plain HTTP on port 80.
#
# Only CloudFront can reach it: the security group allows port 80 from
# CloudFront's origin-facing IP ranges and nothing else. Those ranges are
# shared by every CloudFront distribution, not only this project's.

# AWS-managed list of the IP ranges CloudFront uses to reach origins.
data "aws_ec2_managed_prefix_list" "cloudfront_origin_facing" {
  name = "com.amazonaws.global.cloudfront.origin-facing"
}

module "alb" {
  source  = "terraform-aws-modules/alb/aws"
  version = "~> 10.0"

  name    = "${var.project_name}-${var.environment}" # ALB names: 32 characters at most
  vpc_id  = module.vpc.vpc_id
  subnets = module.vpc.public_subnets # internet-facing, so it needs the public subnets

  # The module defaults to true, which makes `terraform destroy` fail. Fine
  # to turn off in dev; keep it on for anything long-lived.
  enable_deletion_protection = false

  # Inbound: HTTP from CloudFront only. A rule that references a prefix list
  # counts as that list's maximum size (about 55) against the security
  # group's limit of 60 rules, so keep this the only rule that uses it.
  security_group_ingress_rules = {
    cloudfront_http = {
      description    = "HTTP from CloudFront origin-facing servers"
      ip_protocol    = "tcp"
      from_port      = 80
      to_port        = 80
      prefix_list_id = data.aws_ec2_managed_prefix_list.cloudfront_origin_facing.id
    }
  }

  # Outbound: to the API tasks on their container port, for requests and
  # health checks. The matching inbound rule is on the API's security group
  # in ecs.tf.
  security_group_egress_rules = {
    api = {
      description                  = "HTTP to the API tasks"
      ip_protocol                  = "tcp"
      from_port                    = 8080
      to_port                      = 8080
      referenced_security_group_id = module.ecs.services["api"].security_group_id
    }
  }

  listeners = {
    http = {
      port     = 80
      protocol = "HTTP"
      forward = {
        target_group_key = "api"
      }
    }
  }

  target_groups = {
    api = {
      name_prefix = "api-" # a prefix (not a fixed name) lets Terraform create the replacement before deleting the old one
      protocol    = "HTTP"
      port        = 8080
      # Fargate tasks use awsvpc networking, so each task has its own IP and
      # the target group registers IPs, not instances.
      target_type = "ip"

      # ECS registers and deregisters task IPs itself (the load_balancer
      # block on the API service in ecs.tf). Without this, the module tries
      # to attach a fixed target_id.
      create_attachment = false

      # The default is 300 seconds, which makes every deploy wait 5 minutes
      # per old task. API requests are short, and uvicorn drains in 10
      # seconds (stopTimeout in ecs.tf is 15).
      deregistration_delay = 15

      health_check = {
        enabled             = true
        path                = "/health" # liveness route in server/app/routes/health.py
        matcher             = "200"
        interval            = 15
        timeout             = 5
        healthy_threshold   = 2
        unhealthy_threshold = 3
      }
    }
  }

  # No access_logs: they need a bucket with an ELB delivery policy and bill
  # for storage. Add them when debugging traffic needs more than the API's
  # own logs.
  #
  # No tags: the provider's default_tags in versions.tf apply Project,
  # Environment and Terraform to everything.
}
