package metrics

import (
	"os"

	"github.com/prometheus/client_golang/prometheus"
)

// BuildInfo публикует версию приложения. Стратегии деплоя (canary, blue/green)
// можно различать по метрике: wave_build_info{service="auth",version="v2"} 1
var BuildInfo = prometheus.NewGaugeVec(
	prometheus.GaugeOpts{
		Name: "wave_build_info",
		Help: "Application version, always 1",
	},
	[]string{"service", "version"},
)

// Version возвращает версию из APP_VERSION. Переменная не задана — "dev".
func Version() string {
	if v := os.Getenv("APP_VERSION"); v != "" {
		return v
	}
	return "dev"
}

// InitBuildInfo регистрирует wave_build_info и выставляет текущую версию.
// Вызывать один раз после flag.Parse, когда известно имя сервиса.
func InitBuildInfo(service string) {
	prometheus.MustRegister(BuildInfo)
	BuildInfo.WithLabelValues(service, Version()).Set(1)
}
