variable "env" {
  type = string
}

variable "region" {
  type    = string
  default = "us-east-1"
}

variable "cluster_name" {
  type = string
}

variable "service_names" {
  description = "ECS service names to show on the dashboard and alarm on"
  type        = list(string)
}

variable "alb_arn_suffix" {
  type = string
}

variable "target_group_arn_suffix" {
  type = string
}

variable "appserver_log_group" {
  type = string
}

variable "capacity_provider_name" {
  type = string
}

variable "asg_name" {
  type = string
}