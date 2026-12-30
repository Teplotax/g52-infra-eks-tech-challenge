# observabilidade do ambiente no new relic: dashboard, monitor de uptime e alertas.
# só cria se o ambiente tiver o secret NEW_RELIC_API_KEY (user key, NRAK-...)

locals {
  # só o "tem chave?" sai do valor sensível, dá pra usar em count/for_each
  newrelic_enabled = nonsensitive(var.newrelic_api_key != "")

  # nomes definidos no configmap de cada serviço (NEW_RELIC_APP_NAME)
  nr_os      = "os-service-${var.environment}"
  nr_billing = "billing-service-${var.environment}"
  nr_apps    = join(", ", [for s in ["os", "billing", "execution"] : "'${s}-service-${var.environment}'"])
  nr_lambda  = "g52-lambda-auth-${var.environment}"
  nr_monitor = "g52 health (${var.environment})"
}

# rest api compartilhado (g52-infra-gateway); o monitor pinga o /<ambiente>/health dele
data "aws_api_gateway_rest_api" "this" {
  count = local.newrelic_enabled ? 1 : 0
  name  = var.api_name
}

resource "newrelic_one_dashboard_json" "this" {
  count = local.newrelic_enabled ? 1 : 0

  json = templatefile("${path.module}/dashboard.json.tftpl", {
    account_id = var.newrelic_account_id
    env        = var.environment
    os         = local.nr_os
    billing    = local.nr_billing
    apps       = local.nr_apps
    cluster    = var.cluster_name
    lambda     = local.nr_lambda
  })
}

# ping não conta na cota de checks sintéticos do plano free
resource "newrelic_synthetics_monitor" "health" {
  count = local.newrelic_enabled ? 1 : 0

  name              = local.nr_monitor
  type              = "SIMPLE"
  period            = "EVERY_5_MINUTES"
  status            = "ENABLED"
  uri               = "https://${data.aws_api_gateway_rest_api.this[0].id}.execute-api.${var.aws_region}.amazonaws.com/${var.environment}/health"
  validation_string = "os-service" # o /health responde pelo /os/info
  verify_ssl        = true
  locations_public  = ["US_EAST_1"]
}

resource "newrelic_alert_policy" "this" {
  count = local.newrelic_enabled ? 1 : 0

  name                = "G52 Tech Challenge (${var.environment})"
  incident_preference = "PER_CONDITION"
}

# condições: chave = nome do alerta. Com timer a janela fecha sem esperar dado novo,
# que é o caso dos eventos raros; com delay ela depende de dado chegando o tempo todo
locals {
  nr_conditions = {
    "Falha no processamento de OS" = {
      query     = "SELECT count(*) FROM Transaction WHERE appName IN (${local.nr_apps}) AND request.uri LIKE '/ordensDeServico%' AND http.statusCode >= 500"
      threshold = 0
      duration  = 300
      occur     = "at_least_once"
      timer     = 60
    }
    "Mensagem na DLQ" = {
      query     = "SELECT max(mensagens) FROM FilaDlq WHERE appName = '${local.nr_os}' FACET fila"
      threshold = 0
      duration  = 300
      occur     = "at_least_once"
      delay     = 120
    }
    "Compensação da saga falhou" = {
      query     = "SELECT count(*) FROM SagaAvancou WHERE appName = '${local.nr_os}' AND estado = 'FALHA_COMPENSACAO'"
      threshold = 0
      duration  = 300
      occur     = "at_least_once"
      timer     = 60
    }
    # sagas que começaram a compensar sobre todas as que andaram na última hora
    "Taxa de compensação alta (> 30%)" = {
      query     = "SELECT filter(uniqueCount(sagaId), WHERE estado = 'COMPENSANDO' AND estadoAnterior = 'EM_ANDAMENTO') / uniqueCount(sagaId) * 100 FROM SagaAvancou WHERE appName = '${local.nr_os}'"
      threshold = 30
      duration  = 3600
      occur     = "at_least_once"
      timer     = 60
      janela    = 3600
      passo     = 300
    }
    # 401 também conta: segredo do webhook errado recusa todas as notificações
    "Falha no webhook do Mercado Pago" = {
      query     = "SELECT count(*) FROM Transaction WHERE appName = '${local.nr_billing}' AND request.uri LIKE '/webhooks/%' AND http.statusCode >= 400"
      threshold = 0
      duration  = 300
      occur     = "at_least_once"
      timer     = 60
    }
    "Falha de integração (e-mail/Mercado Pago)" = {
      query     = "SELECT count(*) FROM IntegracaoFalha WHERE appName IN (${local.nr_apps})"
      threshold = 0
      duration  = 300
      occur     = "at_least_once"
      timer     = 60
    }
    "Erros na Lambda de autenticação" = {
      query     = "SELECT sum(provider.errors.Sum) FROM ServerlessSample WHERE entityName LIKE '${local.nr_lambda}%'"
      threshold = 0
      duration  = 300
      occur     = "at_least_once"
      # integração aws chega por polling, com atraso
      delay     = 900
    }
    "Latência p95 alta (> 2s)" = {
      query     = "SELECT percentile(duration, 95) FROM Transaction WHERE appName IN (${local.nr_apps}) AND transactionType = 'Web' AND request.uri NOT LIKE '/actuator%' FACET appName"
      threshold = 2
      duration  = 300
      occur     = "all"
      delay     = 120
    }
    "Taxa de erro alta (> 5%)" = {
      query     = "SELECT percentage(count(*), WHERE http.statusCode >= 500) FROM Transaction WHERE appName IN (${local.nr_apps}) AND transactionType = 'Web' AND request.uri NOT LIKE '/actuator%' FACET appName"
      threshold = 5
      duration  = 300
      occur     = "all"
      delay     = 120
    }
    "App fora do ar (healthcheck)" = {
      query     = "SELECT count(*) FROM SyntheticCheck WHERE monitorName = '${local.nr_monitor}' AND result = 'FAILED'"
      threshold = 0
      duration  = 900
      occur     = "at_least_once"
      timer     = 60
    }
  }
}

resource "newrelic_nrql_alert_condition" "this" {
  for_each = { for nome, cond in local.nr_conditions : nome => cond if local.newrelic_enabled }

  policy_id                    = newrelic_alert_policy.this[0].id
  type                         = "static"
  name                         = each.key
  enabled                      = true
  violation_time_limit_seconds = 86400

  nrql {
    query = each.value.query
  }

  critical {
    operator              = "above"
    threshold             = each.value.threshold
    threshold_duration    = each.value.duration
    threshold_occurrences = each.value.occur
  }

  aggregation_window = try(each.value.janela, 60)
  slide_by           = try(each.value.passo, null)
  aggregation_method = can(each.value.timer) ? "event_timer" : "event_flow"
  aggregation_timer  = try(each.value.timer, null)
  aggregation_delay  = try(each.value.delay, null)
}

# notificação por e-mail (opcional); sem e-mail os alertas só abrem issues no new relic
resource "newrelic_notification_destination" "email" {
  count = local.newrelic_enabled && var.newrelic_alert_email != "" ? 1 : 0

  name = "g52-email-${var.environment}"
  type = "EMAIL"

  property {
    key   = "email"
    value = var.newrelic_alert_email
  }
}

resource "newrelic_notification_channel" "email" {
  count = local.newrelic_enabled && var.newrelic_alert_email != "" ? 1 : 0

  name           = "g52-email-${var.environment}"
  type           = "EMAIL"
  destination_id = newrelic_notification_destination.email[0].id
  product        = "IINT"

  property {
    key   = "subject"
    value = "[g52 ${var.environment}] {{issueTitle}}"
  }
}

resource "newrelic_workflow" "this" {
  count = local.newrelic_enabled && var.newrelic_alert_email != "" ? 1 : 0

  name                  = "g52-${var.environment}"
  muting_rules_handling = "NOTIFY_ALL_ISSUES"

  issues_filter {
    name = "policy"
    type = "FILTER"

    predicate {
      attribute = "labels.policyIds"
      operator  = "EXACTLY_MATCHES"
      values    = [newrelic_alert_policy.this[0].id]
    }
  }

  destination {
    channel_id = newrelic_notification_channel.email[0].id
  }
}
