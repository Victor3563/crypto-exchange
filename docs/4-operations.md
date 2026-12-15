# Маршрутизация, доставка и мониторинг

## MAPPING. Маршруты и повторы

В обоих окружениях [Gateway `exchange-gateway`](../deploy/exchange/templates/ingress.yaml) выбирает поды входного шлюза по метке `istio: ingressgateway`. Шлюз принимает HTTPS на порту 443 и использует сертификат `exchange-tls` из `istio-ingress`. [Маршрут](../deploy/exchange/values.yaml) зависит от имени хоста, метода и пути. Торги и кошелёк доступны только в активном регионе.

Номера связей и условия повторов взяты из [контрактов](2-architecture.md#3-контракты-contracts). В третьем столбце указаны [общий бюджет, таймаут одной попытки, число попыток и пауза](2-architecture.md#5-задержки-budget). Время приведено в миллисекундах. Первая попытка входит в общее число.

| Связь | Операция и идемпотентность | Бюджет / таймаут / попытки / пауза | VirtualService и маршрут | timeout | retries |
|---|---|---|---|---|---|
| 1a | Заявка (`submitTradingCommand`), да | 50 / 50 / 1 / 0 | `exchange-trading` / `orders` | 50ms | `attempts: 0` |
| 1b | Решение оператора (`applyAdminCommand`), да | 50 / 50 / 1 / 0 | `exchange-trading` / `admin` | 50ms | `attempts: 0` |
| 2a | Снимок стакана (`getSnapshot`), да | 150 / 150 / 1 / 0 | `exchange-feed` / `snapshot` | 150ms | `attempts: 0` |
| 2b | Открыть подписку (`openStream`), нет | 150 / 150 / 1 / 0 | `exchange-feed` / `stream` | 150ms | `attempts: 0` |
| 12a | Портфель (`getAccount`), да | 250 / 250 / 1 / 0 | `exchange-read-api` / `portfolio` | 250ms | `attempts: 0` |
| 12b | История за последние 30 дней (`queryHistory`), да | 500 / 500 / 1 / 0 | `exchange-read-api` / `recent` | 500ms | `attempts: 0` |
| 12c | История старше 30 дней (`queryHistory`), да | 3 000 / 3 000 / 1 / 0 | `exchange-read-api` / `archive` | 3s | `attempts: 0` |
| 13a | Адрес пополнения или вывод (`submitWalletCommand`), да | 1 000 / 1 000 / 1 / 0 | `exchange-wallet` / `transfer` | 1s | `attempts: 0` |
| 13b | Статус перевода (`getTransfer`), да | 250 / 250 / 1 / 0 | `exchange-wallet` / `status` | 250ms | `attempts: 0` |
| 14 | Вход или подтверждение действия (`identityCommand`), да | 5 000 / 5 000 / 1 / 0 | `exchange-identity` / `identity` | 5s | `attempts: 0` |
| 18a | Зачисление, резерв, его снятие или списание (`postWalletPosting`), да | 85 / 40 / 2 / 5 | `exchange-postings` / `posting` | 85ms | `attempts: 1`, `perTryTimeout: 40ms`, `retryOn: 503,504,connect-failure,reset,refused-stream`, `backoff: 5ms` |
| 18b | Сохранить подписанный вывод (`postWalletPosting`), да | 1 200 / 1 200 / 1 / 0 | `exchange-postings` / `signed` | 1200ms | `attempts: 0` |
| 18c | Узнать решение оператора (`getWithdrawalDecision`), да | 100 / 100 / 1 / 0 | `exchange-postings` / `decision` | 100ms | `attempts: 0` |

В [запросе истории](../api/read-api.openapi.yaml) клиент указывает начало периода в поле `from`. [Фильтр шлюза](../deploy/gateway/history.yaml) учитывает часовой пояс. Если с начала периода прошло больше 30 дней, шлюз даёт сервису 3 с на чтение из архива. Для недавней истории действует таймаут 500 мс. Это правило работает и при переходе на следующую страницу.

По [внутреннему маршруту](../deploy/exchange/templates/mesh.yaml) к ядру может обращаться только кошелёк. Istio проверяет [служебную учётную запись](https://istio.io/latest/docs/reference/config/security/authorization-policy/) `exchange-wallet` из пространства `exchange`. Для 18a и 18b путь совпадает. [Прокси кошелька](../deploy/exchange/templates/wallet-routing.yaml) читает вид операции из поля `kind` в теле запроса. Для 18a он разрешает повтор при наличии ключа `Idempotency-Key`. Сохранение подписанного вывода и запросы с неизвестным видом операции прокси не повторяет.

Для выбора маршрута каждый фильтр выставляет служебный заголовок. Если клиент прислал такой заголовок сам, фильтр сначала удаляет его. До приложения служебный заголовок не доходит.

Для 18a бюджет составляет 40 + 5 + 40 = 85 мс. При ответе 503 или 504, обрыве соединения или отказе открыть поток прокси может один раз отправить те же данные с прежним ключом. Повторный запрос идёт на тот же узел, поскольку только он принимает изменения. Ядро [проверяет](../db/postgres.sql), сохранился ли результат первой попытки. Сам [кошелёк](../deploy/charts/wallet/values.yaml) отправляет запрос один раз. Если ответ по 18b потерян, перед отправкой перевода в сеть нужно убедиться, что подпись сохранилась и на резервном узле.

**Остальные связи.** Балансировщик (22, 23) передаёт запрос без повтора. Для 2b лимит 150 мс относится к открытию WebSocket. Обновления по 2c и 2d идут по уже открытому соединению. При разрыве клиент возобновляет подписку с последнего номера.

Таймауты запросов к БД (3, 4, 15, 16, 17, 24–27, 33) и повторы транзакций задаются в вызывающем сервисе. Для внешних систем (5–9, 19) и S3 (10, 20, 21) таймауты и повторы настраиваются в клиентских библиотеках приложений. Для копирования и восстановления (11, 31, 32) эти настройки задаёт агент резервного копирования, а для репликации (28–30) их задаёт PostgreSQL.

## POOL. Балансировка запросов портфеля и истории

Пока один под загружает страницу архива, другой может ответить на несколько запросов портфеля. Поэтому [правило `exchange-read-api`](../deploy/exchange/templates/mesh.yaml) учитывает число незавершённых запросов на каждой реплике.

| Поле | Значение | Влияние на запросы при нагрузке или отказе |
|---|---|---|
| `trafficPolicy.loadBalancer.simple` | `LEAST_REQUEST` | Прокси сравнивает две случайные реплики и направляет запрос той, у которой меньше активных запросов. |
| `trafficPolicy.connectionPool.tcp.maxConnections` | 4096 | Каждый прокси может открыть до 4 096 соединений с сервисом. Когда свободных соединений нет, в очереди могут ждать до 128 запросов. Дальше прокси отвечает 503. |
| `trafficPolicy.outlierDetection.consecutive5xxErrors` | 5 | После пяти ответов 5xx подряд прокси исключает реплику как минимум на 30 с. Одновременно можно исключить не больше половины реплик. В dev единственная реплика остаётся в работе. |

## Доставка через Argo CD

В [dev](../deploy/argocd/dev.yaml) три объекта Application отвечают за приложения биржи, настройки шлюза и мониторинг. В [prod](../deploy/argocd/prod.yaml) три ApplicationSet создают такой же комплект в каждом из пяти регионов. Адреса кластеров условные. Для доставки нужны зарегистрированные в Argo CD кластеры и заранее созданные пространства имён.

Argo CD берёт [общий чарт](../deploy/exchange/Chart.yaml) из ветки `dz4`, подставляет `values-dev.yaml` или `values-prod.yaml` и передаёт регион в `global.region`. Чарт подключает библиотеку шаблонов напрямую. Все зависимости лежат в Git. Имя релиза везде `exchange`. Argo CD 3.6.6 [отслеживает ресурсы по аннотации](https://argo-cd.readthedocs.io/en/stable/user-guide/resource_tracking/), поэтому метка `app.kubernetes.io/instance` сохраняет имя релиза. По ней сервисы находят поды.

- **Dev.** Argo CD автоматически применяет изменения, удаляет исчезнувшие из Git ресурсы и исправляет ручные правки. Так в тестовом кластере можно проверить результат каждого изменения в ветке.
- **Prod.** После проверки в dev оператор выбирает тот же коммит и запускает синхронизацию по регионам. Перед удалением ресурсов он сверяет список и отдельно включает `Prune`. Отклонения от Git исправляет вручную, чтобы не отменить экстренные правки во время сбоя. Если регион убрали из ApplicationSet, уже развёрнутые ресурсы остаются в кластере.

В prod число реплик `exchange-read-api` задаёт HPA. При первой установке чарт пропускает `spec.replicas`. В дальнейшем Argo CD игнорирует это поле только у данного Deployment. Настройка [`RespectIgnoreDifferences=true`](https://argo-cd.readthedocs.io/en/stable/user-guide/sync-options/#respect-ignore-differences-configs) сохраняет число реплик и при синхронизации.

[Права проектов](../deploy/argocd/projects.yaml) ограничены репозиторием биржи, списком кластеров, пространством имён и типами ресурсов. Ни один проект не может менять ресурсы уровня кластера.

- В `exchange` права зависят от региона. Торговое ядро и кошелёк работают только в Токио и Сингапуре. В остальных регионах проект не может создавать роли для выбора ведущего, менять политику доступа к ядру или настраивать фильтр кошелька.
- В `istio-ingress` отдельный проект устанавливает [фильтр истории и Telemetry](../deploy/gateway/).
- Argo CD ищет PodMonitor и PrometheusRule в [каталоге мониторинга](../monitoring/) и его подкаталогах, затем устанавливает их в `monitoring`.

## SCRAPE. Сбор метрик

Prometheus ищет PodMonitor и PrometheusRule с меткой `monitoring: exchange` в пространстве `monitoring`. Селекторы заданы в [dev](../infra/platform/monitoring-values-dev.yaml) и [prod](../infra/platform/monitoring-values-prod.yaml). [Первый PodMonitor](../monitoring/scrape/ingress.yaml) находит шлюз в `istio-ingress`, [второй](../monitoring/scrape/workloads.yaml) выбирает поды приложений в `exchange`.

У всех подов приложений есть метка `app.kubernetes.io/instance=exchange`. В столбце «Селектор» для них указано значение второй метки, `app.kubernetes.io/name`. Один селектор `In` охватывает все пять приложений. Каждый под отдаёт метрики приложения и прокси на разных портах.

| Источник | Вид и имя ресурса сбора | Селектор | Порт | Путь | interval |
|---|---|---|---|---|---|
| Входной шлюз | PodMonitor `exchange-ingress` | `istio=ingressgateway` | `http-envoy-prom` (15090) | `/stats/prometheus` | 15s |
| Торговое ядро и резерв | PodMonitor `exchange-workloads` | `trading` | `metrics` (9090) | `/metrics` | 15s |
| Прокси ядра | PodMonitor `exchange-workloads` | `trading` | `http-envoy-prom` (15090) | `/stats/prometheus` | 15s |
| Рассылка котировок | PodMonitor `exchange-workloads` | `feed` | `metrics` (9090) | `/metrics` | 15s |
| Прокси рассылки | PodMonitor `exchange-workloads` | `feed` | `http-envoy-prom` (15090) | `/stats/prometheus` | 15s |
| Портфель, история и обработка журнала | PodMonitor `exchange-workloads` | `read-api` | `metrics` (9090) | `/metrics` | 15s |
| Прокси портфеля и истории | PodMonitor `exchange-workloads` | `read-api` | `http-envoy-prom` (15090) | `/stats/prometheus` | 15s |
| Кошелёк и обработка переводов | PodMonitor `exchange-workloads` | `wallet` | `metrics` (9090) | `/metrics` | 15s |
| Прокси кошелька | PodMonitor `exchange-workloads` | `wallet` | `http-envoy-prom` (15090) | `/stats/prometheus` | 15s |
| Вход и проверка личности | PodMonitor `exchange-workloads` | `identity` | `metrics` (9090) | `/metrics` | 15s |
| Прокси сервиса входа | PodMonitor `exchange-workloads` | `identity` | `http-envoy-prom` (15090) | `/stats/prometheus` | 15s |

Обработчики работают внутри приложений и отдают метрики вместе с ними. Prometheus опрашивает поды напрямую, поэтому видит и резервные экземпляры ядра. Сервис торгов направляет клиентские запросы только ведущему.

[PeerAuthentication](../deploy/exchange/templates/mesh.yaml) требует строгий mTLS для всех пяти приложений. Исключение действует только на порту 9090. Через него Prometheus получает [метрики приложения](../deploy/charts/exchange-common/templates/_deployment.tpl) по HTTP без собственного прокси. Порт 15090 обслуживает сам Envoy. Объединение метрик отключено в подах приложений. Адрес на порту 15020 не опрашиваем.

За самое короткое окно `rate` (5 минут) при опросе раз в 15 с получаем 20 измерений. Даже при нескольких пропусках их будет больше четырёх.

## SLI. Подача, изменение и отмена заявки

Для [торговых команд](../api/trading.openapi.yaml) используем [метрики шлюза](2-architecture.md#7-что-измеряем-metrics). [Telemetry](../deploy/gateway/telemetry.yaml) ставит метку `scenario="trading_commands"` только для `POST /v1/trading/commands` на `trading.exchange.example`. Запросы оператора идут по другому пути.

[PodMonitor шлюза](../monitoring/scrape/ingress.yaml) добавляет метку `exchange_sli="trading_commands"` только к этому сценарию со стороны отправителя ([`reporter="source"`](https://istio.io/latest/docs/reference/config/metrics/)). Для ответов 400, 401, 403, 404, 409, 422 и 429 он снимает эту метку. Такие ответы остаются в метриках шлюза. В расчёт SLI они не входят. Прокси приложений эту метку не получают, поэтому запрос учитывается один раз.

| НФТ | SLO и окно | Бюджет ошибок | Ряд и файл правил | Бакет | Алерт | Окна и порог алерта | severity |
|---|---|---|---|---|---|---|---|
| [§7.2. Доступность торговли](1-requirements.md#72-доступность) | 99,99% корректных ответов за 30 дней | 0,01%, около 2,6 млн ошибок | `trading:availability_bad_ratio:30d` в [trading.yaml](../monitoring/rules/trading.yaml) | - | `TradingAvailabilityFastBurn` | 1 ч и 5 мин, в обоих окнах выше 14,4 × 0,01% = 0,144% | `page` |
| [§7.1. Ответ на заявку](1-requirements.md#71-задержка) | Не менее 99% заявок за 30 дней получили корректный ответ за 50 мс или быстрее (p99) | 1%, около 260 млн опозданий или ошибок | `trading:latency_bad_ratio:30d` в [trading.yaml](../monitoring/rules/trading.yaml) | 50 мс | `TradingLatencyFastBurn` | 1 ч и 5 мин, в обоих окнах выше 14,4 × 1% = 14,4% | `page` |

Оба бюджета рассчитаны на [26 млрд допустимых попыток за 30 дней](2-architecture.md#6-цели-обслуживания-slo). Для доступности берём внутреннюю цель 99,99%.

- **Доступность.** Число попыток берём из `istio_requests_total`. Исключаем запросы с ошибками в данных, без нужных прав и сверх разрешённой частоты. Ответ 200 считаем успешным, даже если биржа отклонила заявку из-за недостатка средств. Сбой сервера или таймаут считаем ошибкой.
- **Задержка.** По `istio_request_duration_milliseconds_bucket` считаем, сколько из этих попыток завершилось корректным ответом за 50 мс или быстрее. Быстрый ответ с ошибкой не улучшает показатель. Граница 50 мс уже есть в [стандартном наборе Istio](https://istio.io/latest/docs/reference/config/annotations/). В [Prometheus 3](https://prometheus.io/docs/prometheus/latest/migration/) она записана как `le="50.0"`.

За 30 дней Prometheus считает число попыток (`trading:attempts:30d`) и долю ошибок по каждому показателю. Для коротких окон используем `rate`. Если запросы были, а успешных ответов нет, доля ошибок равна 100%. Если запросов не было, показатель не вычисляется.

Обычно все заявки идут в Токио. При переключении на Сингапур каждый Prometheus хранит данные своего региона. Для общего итога за те же 30 дней умножаем долю ошибок каждого региона на число его попыток, складываем результаты и делим на общее число попыток. Регионы без заявок пропускаем.

[Правила расчёта и оповещения](../monitoring/rules/trading.yaml) входят в один PrometheusRule. Оператор передаёт их Prometheus. Долю ошибок за 30 дней пересчитываем раз в 15 минут. Для оповещений раз в 30 с проверяем окна в один час и пять минут.

Порог выбрали так, чтобы заметить расход 2% месячного бюджета за час. При равномерном трафике это в 0,02 × 30 × 24 = 14,4 раза быстрее допустимого. Оповещение приходит, только если порог превышен в обоих окнах. Так краткий сбой, который уже закончился, не вызовет тревогу из-за высокой доли ошибок за час. В каждом кластере Prometheus отправляет оповещения в Alertmanager. Для подключения указаны имя сервиса `alertmanager`, пространство имён `monitoring` и порт `web`.

**Хранение.** В [prod](../infra/platform/monitoring-values-prod.yaml) увеличили срок хранения с 7 до 32 дней. Когда [HPA](../deploy/exchange/values-prod.yaml) увеличивает число реплик сервиса чтения до шести, в Токио работают 18 подов приложений с 18 прокси и [три пода шлюза](../infra/platform/gateway-values-prod.yaml). Для оценки закладываем по 5 тыс. рядов на каждый из 36 источников в подах приложений, по 20 тыс. на под шлюза и 10 тыс. на остальные метрики. Всего около 250 тыс. активных рядов на кластер.

При опросе раз в 15 с и [2 байтах на измерение](https://prometheus.io/docs/prometheus/latest/storage/) за 32 дня получаем 250 000 × 32 × 86 400 / 15 × 2 ≈ 92 ГБ. С двойным запасом нужно около 185 ГБ. Прежнего тома на 100 ГиБ для этого недостаточно. На томе 512 ГиБ ограничили объём данных до 420 ГБ, чтобы оставить место для журнала и уплотнения блоков. Если том уже создан, его нужно [расширить отдельно](https://prometheus-operator.dev/docs/platform/storage/#resizing-volumes). В dev храним данные сутки.

## Локальная проверка

Из корня репозитория в PowerShell 7.7.0 запускаем одну команду. В PATH нужны Bash 5.2, Terraform 1.12.2, Helm 3.18.6, kubeconform 0.7.0, promtool 3.17.0 и Python 3.12 с PyYAML 6.0.3. Для загрузки чартов, провайдеров и схем нужен доступ к сети.

```powershell
./scripts/check.ps1
```

[Скрипт](../scripts/check.ps1) проверяет синтаксис установки PostgreSQL и выполняет `fmt -check -recursive`, `init -backend=false` и `validate` в обоих каталогах Terraform. Файлы значений платформы сверены с окружениями и регионами из [tfvars](../infra/platform/envs/).

Для [приложений](../scripts/check-apps.ps1) и [платформы](../scripts/check-platform.ps1) выполняются `helm lint --strict` и `helm template`. Релиз биржи проверяется в dev и пяти регионах prod. В обоих окружениях проверяются base, istiod, gateway и kube-prometheus-stack. Для последнего включён `--include-crds`.

[Скрипт проверки](../scripts/check-manifests.py) запускает `kubeconform -strict` для результатов Helm, манифестов Argo CD, шлюза и мониторинга. Для Kubernetes 1.34.0 используются [строгие схемы](https://github.com/yannh/kubernetes-json-schema/tree/master/v1.34.0-standalone-strict) и [схема CustomResourceDefinition](https://github.com/kubernetes/kubernetes/blob/v1.34.0/api/openapi-spec/v3/apis__apiextensions.k8s.io__v1_openapi.json). Схемы дополнительных ресурсов берутся из чартов Istio base 1.32.1 и kube-prometheus-stack 96.2.1, а также из [CRD Argo CD 3.6.6](https://github.com/argoproj/argo-cd/tree/v3.6.6/manifests/crds).

Скрипт сверяет регионы Argo CD с настройками Terraform и проверяет, что права каждого проекта соответствуют набору устанавливаемых ресурсов. В конце он извлекает `spec` из каждого PrometheusRule и запускает `promtool check rules`.
