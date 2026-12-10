locals {
  cpu_metrics = [for s in var.service_names :
    ["AWS/ECS", "CPUUtilization", "ClusterName", var.cluster_name, "ServiceName", s]
  ]
  mem_metrics = [for s in var.service_names :
    ["AWS/ECS", "MemoryUtilization", "ClusterName", var.cluster_name, "ServiceName", s]
  ]
  task_metrics = [for s in var.service_names :
    ["ECS/ContainerInsights", "RunningTaskCount", "ClusterName", var.cluster_name, "ServiceName", s]
  ]
}

resource "aws_cloudwatch_dashboard" "ecs" {
  dashboard_name = "${var.env}-yelb-ecs"

  dashboard_body = jsonencode({
    widgets = [
      {
        type = "metric", x = 0, y = 0, width = 12, height = 6
        properties = {
          title = "Service CPU %", region = var.region, view = "timeSeries"
          stat  = "Average", period = 60, metrics = local.cpu_metrics
        }
      },
      {
        type = "metric", x = 12, y = 0, width = 12, height = 6
        properties = {
          title = "Service Memory %", region = var.region, view = "timeSeries"
          stat  = "Average", period = 60, metrics = local.mem_metrics
        }
      },
      {
        type = "metric", x = 0, y = 6, width = 12, height = 6
        properties = {
          title = "Running tasks (Container Insights)", region = var.region, view = "timeSeries"
          stat  = "Average", period = 60, metrics = local.task_metrics
        }
      },
      {
        type = "metric", x = 12, y = 6, width = 12, height = 6
        properties = {
          title = "ALB requests & 5xx", region = var.region, view = "timeSeries"
          stat  = "Sum", period = 60
          metrics = [
            ["AWS/ApplicationELB", "RequestCount", "LoadBalancer", var.alb_arn_suffix],
            ["AWS/ApplicationELB", "HTTPCode_Target_5XX_Count", "LoadBalancer", var.alb_arn_suffix],
            ["AWS/ApplicationELB", "HTTPCode_ELB_5XX_Count", "LoadBalancer", var.alb_arn_suffix],
          ]
        }
      },
      {
        type = "metric", x = 0, y = 12, width = 12, height = 6
        properties = {
          title = "ALB target response time (p95)", region = var.region, view = "timeSeries"
          stat  = "p95", period = 60
          metrics = [
            ["AWS/ApplicationELB", "TargetResponseTime", "LoadBalancer", var.alb_arn_suffix],
          ]
        }
      },
      {
        type = "log", x = 12, y = 12, width = 12, height = 6
        properties = {
          title  = "Appserver errors"
          region = var.region
          view   = "table"
          query  = "SOURCE '${var.appserver_log_group}' | fields @timestamp, @logStream, @message | filter @message like /(?i)error/ | sort @timestamp desc | limit 50"
        }
      },
    ]
  })
}


resource "aws_cloudwatch_metric_alarm" "service_cpu" {
  for_each            = toset(var.service_names)
  alarm_name          = "${var.env}-${each.key}-cpu-high"
  alarm_description   = "${each.key}: average CPU > 80% for 3 minutes"
  namespace           = "AWS/ECS"
  metric_name         = "CPUUtilization"
  dimensions          = { ClusterName = var.cluster_name, ServiceName = each.key }
  statistic           = "Average"
  period              = 60
  evaluation_periods  = 3
  comparison_operator = "GreaterThanThreshold"
  threshold           = 80
}

resource "aws_cloudwatch_metric_alarm" "service_memory" {
  for_each            = toset(var.service_names)
  alarm_name          = "${var.env}-${each.key}-memory-high"
  alarm_description   = "${each.key}: average memory > 80% for 3 minutes"
  namespace           = "AWS/ECS"
  metric_name         = "MemoryUtilization"
  dimensions          = { ClusterName = var.cluster_name, ServiceName = each.key }
  statistic           = "Average"
  period              = 60
  evaluation_periods  = 3
  comparison_operator = "GreaterThanThreshold"
  threshold           = 80
}

resource "aws_cloudwatch_metric_alarm" "service_no_tasks" {
  for_each            = toset(var.service_names)
  alarm_name          = "${var.env}-${each.key}-no-running-tasks"
  alarm_description   = "${each.key}: no running tasks"
  namespace           = "ECS/ContainerInsights"
  metric_name         = "RunningTaskCount"
  dimensions          = { ClusterName = var.cluster_name, ServiceName = each.key }
  statistic           = "Minimum"
  period              = 60
  evaluation_periods  = 2
  comparison_operator = "LessThanThreshold"
  threshold           = 1
  treat_missing_data  = "breaching"
}


resource "aws_cloudwatch_metric_alarm" "target_5xx" {
  alarm_name          = "${var.env}-yelb-ecs-target-5xx"
  alarm_description   = "Targets returned more than 5 5xx responses per minute"
  namespace           = "AWS/ApplicationELB"
  metric_name         = "HTTPCode_Target_5XX_Count"
  dimensions          = { LoadBalancer = var.alb_arn_suffix, TargetGroup = var.target_group_arn_suffix }
  statistic           = "Sum"
  period              = 60
  evaluation_periods  = 2
  comparison_operator = "GreaterThanThreshold"
  threshold           = 5
  treat_missing_data  = "notBreaching"
}