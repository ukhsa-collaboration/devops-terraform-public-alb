locals {
  waf_name        = "${var.name}-waf"
  waf_metric_name = replace(substr(local.waf_name, 0, 128), "-", "")
  waf_managed_rule_enforcement_defaults = {
    AWSManagedRulesAmazonIpReputationList = true
    AWSManagedRulesCommonRuleSet          = true
    AWSManagedRulesKnownBadInputsRuleSet  = true
  }
  waf_managed_rule_enforcement = merge(local.waf_managed_rule_enforcement_defaults, var.waf_managed_rules)
  waf_managed_rule_definitions = [
    {
      name          = "AWSManagedRulesAmazonIpReputationList"
      priority      = 10
      metric_suffix = "IpReputation"
    },
    {
      name          = "AWSManagedRulesCommonRuleSet"
      priority      = 20
      metric_suffix = "Common"
    },
    {
      name          = "AWSManagedRulesKnownBadInputsRuleSet"
      priority      = 30
      metric_suffix = "KnownBadInputs"
    },
  ]

  waf_common_rule_set_priority = one([
    for definition in local.waf_managed_rule_definitions : definition.priority
    if definition.name == "AWSManagedRulesCommonRuleSet"
  ])

  waf_body_size_label              = "awswaf:managed:aws:core-rule-set:SizeRestrictions_Body"
  waf_body_size_exemptions_enabled = length(var.waf_body_size_exempt_paths) > 0
  waf_body_size_block_enabled      = local.waf_body_size_exemptions_enabled && local.waf_managed_rule_enforcement["AWSManagedRulesCommonRuleSet"]
  # Count mode still labels oversized requests, which lets
  # BlockOversizedBodyUnlessExempt block them on every non-exempt path.
  waf_body_size_count_override = local.waf_body_size_exemptions_enabled ? {
    AWSManagedRulesCommonRuleSet = {
      SizeRestrictions_BODY = "count"
    }
  } : {}
}

resource "aws_wafv2_web_acl" "this" {
  count = var.enable_waf ? 1 : 0

  name  = local.waf_name
  scope = "REGIONAL"

  default_action {
    allow {}
  }

  dynamic "rule" {
    for_each = local.waf_managed_rule_definitions

    content {
      name     = rule.value.name
      priority = rule.value.priority

      override_action {
        dynamic "none" {
          for_each = local.waf_managed_rule_enforcement[rule.value.name] ? [1] : []
          content {}
        }

        dynamic "count" {
          for_each = local.waf_managed_rule_enforcement[rule.value.name] ? [] : [1]
          content {}
        }
      }

      statement {
        managed_rule_group_statement {
          name        = rule.value.name
          vendor_name = "AWS"

          dynamic "rule_action_override" {
            for_each = merge(
              lookup(var.waf_managed_rule_overrides, rule.value.name, {}),
              rule.value.name == "AWSManagedRulesCommonRuleSet" ? local.waf_body_size_count_override : {}
            )

            content {
              name = rule_action_override.key

              action_to_use {
                dynamic "count" {
                  for_each = rule_action_override.value == "count" ? [1] : []
                  content {}
                }

                dynamic "allow" {
                  for_each = rule_action_override.value == "allow" ? [1] : []
                  content {}
                }

                dynamic "block" {
                  for_each = rule_action_override.value == "block" ? [1] : []
                  content {}
                }
              }
            }
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = substr("${local.waf_metric_name}${rule.value.metric_suffix}", 0, 128)
        sampled_requests_enabled   = true
      }
    }
  }

  dynamic "rule" {
    for_each = local.waf_body_size_block_enabled ? [1] : []

    content {
      name     = "BlockOversizedBodyUnlessExempt"
      priority = local.waf_common_rule_set_priority + 5

      action {
        block {}
      }

      statement {
        and_statement {
          statement {
            label_match_statement {
              scope = "LABEL"
              key   = local.waf_body_size_label
            }
          }

          dynamic "statement" {
            for_each = var.waf_body_size_exempt_paths
            iterator = exempt_path

            content {
              not_statement {
                statement {
                  byte_match_statement {
                    positional_constraint = "EXACTLY"
                    search_string         = exempt_path.value

                    field_to_match {
                      uri_path {}
                    }

                    text_transformation {
                      priority = 0
                      type     = "NONE"
                    }
                  }
                }
              }
            }
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = substr("${local.waf_metric_name}OversizedBody", 0, 128)
        sampled_requests_enabled   = true
      }
    }
  }

  visibility_config {
    cloudwatch_metrics_enabled = true
    metric_name                = local.waf_metric_name
    sampled_requests_enabled   = true
  }

  tags = merge(
    var.tags,
    {
      Name = local.waf_name
    }
  )

  lifecycle {
    precondition {
      condition = !(
        local.waf_body_size_exemptions_enabled &&
        contains(keys(lookup(var.waf_managed_rule_overrides, "AWSManagedRulesCommonRuleSet", {})), "SizeRestrictions_BODY")
      )
      error_message = "waf_body_size_exempt_paths cannot be combined with a SizeRestrictions_BODY override in waf_managed_rule_overrides. Remove one of them."
    }
  }
}

resource "aws_wafv2_web_acl_association" "this" {
  count = var.enable_waf ? 1 : 0

  resource_arn = module.this.arn
  web_acl_arn  = aws_wafv2_web_acl.this[0].arn
}
