-- PostgreSQL. Схемы и параметризованные запросы по CONTRACTS.
-- Разделы FIN, READ и IDENTITY применяются в разных экземплярах БД.
-- Это запросы сервиса, а не файл для последовательного исполнения.
-- $1, $2 и т. д. относятся к запросу под соответствующим пояснением.
-- PREPARE задаёт имя и типы аргументов. Сервис подготавливает запрос один раз,
-- затем исполняет его с нужными значениями в показанных границах транзакции.
-- Операция из нескольких запросов выполняется в одной транзакции. При несовпадении
-- ожидаемой версии, права записи или числа строк сервис делает ROLLBACK.
-- После обрыва он сначала ищет прежний результат. То же содержание возвращает
-- прежний ответ; другой запрос с прежним ключом даёт 409. Ошибки 400/409 не повторяют.
-- Временный сбой повторяют с прежними ключом и данными после сверки результата.
-- Суммы в JSON передаются строками, в расчётах используются numeric, без float.

-- FIN: торговый журнал, очищенная лента и состояние кошелька.
-- Таблицами владеет администратор. Прикладные роли не могут менять схему.
CREATE EXTENSION IF NOT EXISTS pgcrypto;
CREATE SCHEMA exchange;
CREATE SCHEMA wallet;
CREATE ROLE trading_writer NOLOGIN;
CREATE ROLE trading_warm NOLOGIN;
CREATE ROLE feed_reader NOLOGIN;
CREATE ROLE projection_source NOLOGIN;
CREATE ROLE wallet_worker NOLOGIN;
REVOKE ALL ON SCHEMA exchange,wallet FROM PUBLIC;

CREATE TABLE exchange.writer (
 singleton boolean PRIMARY KEY DEFAULT true CHECK(singleton),
 epoch bigint NOT NULL CHECK(epoch>0),owner_id uuid NOT NULL,
 last_sequence bigint NOT NULL DEFAULT 0 CHECK(last_sequence>=0),
 active_region text NOT NULL,replica_region text,replica_application text,
 replica_user text,replica_addr inet,replica_cert_dn text,
 replica_epoch bigint,system_id text NOT NULL,timeline integer NOT NULL,
 replica_system_id text,replica_timeline integer
);
-- Начальную строку и новое право записи устанавливает только управление кластером
-- после отключения старого ведущего: эпоха ($1), владелец ($2), регион ($3),
-- идентификатор системы ($4), история WAL ($5). При переключении эпоха только растёт.
INSERT INTO exchange.writer(singleton,epoch,owner_id,active_region,system_id,timeline)
 VALUES(true,$1,$2,$3,$4,$5);
-- Переключение: прежняя эпоха ($1), новая ($2), владелец ($3), регион ($4), история WAL ($5).
UPDATE exchange.writer SET epoch=$2,owner_id=$3,active_region=$4,timeline=$5,
 replica_epoch=NULL,replica_region=NULL WHERE singleton AND epoch=$1 AND $2>$1;
-- Проверенная копия: эпоха ($1), регион ($2), application_name ($3), пользователь ($4),
-- адрес ($5), имя сертификата ($6), system_id ($7), история WAL ($8).
UPDATE exchange.writer SET replica_region=$2,replica_application=$3,replica_user=$4,
 replica_addr=$5,replica_cert_dn=$6,replica_system_id=$7,replica_timeline=$8,replica_epoch=$1
 WHERE singleton AND epoch=$1 AND active_region<>$2 AND system_id=$7 AND timeline=$8;
-- Прикладной writer может менять только last_sequence, но не owner_id или epoch.

CREATE TABLE exchange.journal (
 global_sequence bigint PRIMARY KEY,event_id uuid NOT NULL UNIQUE,
 fence_epoch bigint NOT NULL,committed_at timestamptz NOT NULL,
 actor_account_id uuid NOT NULL,operation text NOT NULL,
 idempotency_key_hash bytea NOT NULL CHECK(octet_length(idempotency_key_hash)=32),
 request_digest bytea NOT NULL CHECK(octet_length(request_digest)=32),
 client_order_id uuid,record jsonb NOT NULL,
 UNIQUE(actor_account_id,operation,idempotency_key_hash)
);
CREATE UNIQUE INDEX journal_client_order ON exchange.journal(actor_account_id,client_order_id)
 WHERE record->>'command_kind'='place' AND client_order_id IS NOT NULL;
CREATE INDEX journal_time ON exchange.journal(committed_at,global_sequence);
CREATE TABLE exchange.feed_event (
 global_sequence bigint PRIMARY KEY,event_id uuid NOT NULL UNIQUE,
 fence_epoch bigint NOT NULL,committed_at timestamptz NOT NULL,feed_payload jsonb NOT NULL
);
CREATE TABLE exchange.batches (
 batch_id uuid PRIMARY KEY,digest bytea NOT NULL CHECK(octet_length(digest)=32),
 epoch bigint NOT NULL,first_sequence bigint NOT NULL,last_sequence bigint NOT NULL
);
-- Операторские ключи не имеют срока UUIDv7, поэтому их ответы остаются после очистки журнала.
CREATE TABLE exchange.admin_result (
 actor_account_id uuid NOT NULL,key_hash bytea NOT NULL,request_digest bytea NOT NULL,
 event_id uuid NOT NULL UNIQUE,sequence bigint NOT NULL UNIQUE,result jsonb NOT NULL,
 PRIMARY KEY(actor_account_id,key_hash)
);
-- Результаты кошелька не удаляются вместе с семидневным торговым журналом.
-- Сохраняются transfer_id, исходный ключ клиента, подпись и прежнее решение.
CREATE TABLE exchange.wallet_effect (
 transfer_id uuid NOT NULL,kind text NOT NULL,account_id uuid NOT NULL,
 event_id uuid NOT NULL UNIQUE,sequence bigint NOT NULL UNIQUE,fence_epoch bigint NOT NULL,
 request_digest bytea NOT NULL,payload jsonb NOT NULL,result jsonb NOT NULL,
 PRIMARY KEY(transfer_id,kind)
);
CREATE UNIQUE INDEX effect_deposit ON exchange.wallet_effect
 ((payload->>'network'),(payload->>'tx_hash'),((payload->>'output_index')::integer))
 WHERE kind='CreditDeposit';
CREATE UNIQUE INDEX effect_client_withdrawal ON exchange.wallet_effect
 (account_id,(payload->>'client_operation_id'),(payload->>'client_idempotency_key_hash'))
 WHERE kind='ReserveWithdrawal';
CREATE UNIQUE INDEX effect_assertion ON exchange.wallet_effect
 ((payload->>'authorization_assertion_id')) WHERE kind='ReserveWithdrawal';
CREATE UNIQUE INDEX effect_signed_tx ON exchange.wallet_effect
 ((payload->>'network'),(payload->>'tx_hash')) WHERE kind='CommitSignedWithdrawal';
CREATE TABLE exchange.consumer_cursor (
 consumer_id text PRIMARY KEY,sequence bigint NOT NULL DEFAULT 0,
 source_epoch bigint NOT NULL,updated_at timestamptz NOT NULL DEFAULT now()
);
-- Начальные позиции и допустимые имена задаёт администратор. Текущая эпоха ($1).
INSERT INTO exchange.consumer_cursor(consumer_id,source_epoch)
 VALUES('tokyo-warm-1',$1),('tokyo-warm-2',$1),('tokyo-audit',$1),
 ('singapore-warm-1',$1),('singapore-warm-2',$1),('singapore-warm-3',$1),('read-api',$1);
CREATE TABLE exchange.checkpoint (
 checkpoint_id uuid NOT NULL,kind text NOT NULL CHECK(kind IN('financial','feed')),
 sequence bigint NOT NULL,part_no integer NOT NULL CHECK(part_no>=0),
 total_parts integer NOT NULL CHECK(total_parts>0),
 sha256 bytea NOT NULL CHECK(octet_length(sha256)=32),payload bytea NOT NULL,
 CHECK(part_no<total_parts),PRIMARY KEY(checkpoint_id,part_no)
);
CREATE TABLE exchange.checkpoint_manifest (
 checkpoint_id uuid PRIMARY KEY,kind text NOT NULL,sequence bigint NOT NULL,
 total_parts integer NOT NULL,published_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX checkpoint_latest ON exchange.checkpoint_manifest(kind,sequence DESC);
CREATE TABLE exchange.public_seed (
 checkpoint_id uuid NOT NULL,part_no integer NOT NULL,total_parts integer NOT NULL,
 sequence bigint NOT NULL,sha256 bytea NOT NULL,payload bytea NOT NULL,
 PRIMARY KEY(checkpoint_id,part_no)
);
CREATE TABLE exchange.public_seed_manifest (
 checkpoint_id uuid PRIMARY KEY,sequence bigint NOT NULL,total_parts integer NOT NULL,
 published_at timestamptz NOT NULL
);
CREATE INDEX public_seed_latest ON exchange.public_seed_manifest(sequence DESC);

-- 3a. AppendBatch. Один ведущий сначала проверяет команду в памяти:
-- правила пары и счёта, остатки, сумму изменений каждого актива, подпись разрешения,
-- разрешённый адрес, memo и суточный предел. Операции trading/admin/wallet проходят
-- одну очередь. Все изменения доступны только после COMMIT в двух зонах и применения.
-- В активном регионе synchronous_standby_names='ANY 1 (local_az2, local_az3)';
-- удалённый резерв не входит в этот список. Без второй местной зоны запись закрыта.
-- Ключ торговой команды и client_order_id для place: UUIDv7 строчными буквами, не старше
-- 604800 с и не более чем на 30 с в будущем. Иначе 400 без исполнения.
-- Старый order_id разрешён для cancel/replace: срок относится к новому HTTP-ключу.
-- Проверка датированного ключа ($1, текст). Для place так же проверяется client_order_id.
SELECT CASE WHEN $1::text ~ '^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
 THEN to_timestamp(('x'||replace(left($1,13),'-',''))::bit(48)::bigint/1000.0)
 BETWEEN now()-interval '7 days' AND now()+interval '30 seconds' ELSE false END AS valid_key;
-- Кошелёк сохраняет transfer_id и ключ постоянно; новый ключ не обходит старый вывод.
-- Перед сборкой пакета: счёт ($1), область команды ($2), хеш ключа ($3).
SELECT request_digest,record->'result' AS result,global_sequence
 FROM exchange.journal
 WHERE actor_account_id=$1 AND operation=$2 AND idempotency_key_hash=$3;
-- Для place тот же business ID ищется и при новом HTTP-ключе: счёт ($1), ID ($2).
SELECT request_digest,record->'result' AS result FROM exchange.journal
 WHERE actor_account_id=$1 AND client_order_id=$2 AND record->>'command_kind'='place';
-- Для wallet: transfer_id ($1), вид операции ($2). Сравниваются все реквизиты payload.
SELECT request_digest,payload,result,sequence,event_id FROM exchange.wallet_effect
 WHERE transfer_id=$1 AND kind=$2;
-- Для admin: оператор ($1), хеш ключа ($2).
SELECT request_digest,result,sequence,event_id FROM exchange.admin_result
 WHERE actor_account_id=$1 AND key_hash=$2;

-- Сам пакет: ID ($1), SHA-256 ($2), владелец ($3), эпоха ($4), предыдущий номер ($5),
-- JSON-массив ($6) объектов {record: JournalEvent, feed_payload: FeedEvent}.
-- Go валидирует обе схемы, их совпадающие ID/время/порядок и полный размер до записи.
-- Пакет содержит только новые команды. Уже выполненные возвращаются по запросам выше.
-- Конфликт UNIQUE откатывает весь пакет; после него сервис сверяет прежние результаты.
BEGIN;
SET LOCAL synchronous_commit='on';
PREPARE append_batch(uuid,bytea,uuid,bigint,bigint,jsonb) AS
WITH locked AS MATERIALIZED (
 SELECT * FROM exchange.writer WHERE singleton AND owner_id=$3 AND epoch=$4
 AND last_sequence=$5 FOR UPDATE
), input AS MATERIALIZED (
 SELECT x.value->'record' r,x.value->'feed_payload' f,x.n
 FROM jsonb_array_elements($6::jsonb) WITH ORDINALITY x(value,n)
), valid AS MATERIALIZED (
 SELECT w.* FROM locked w
 WHERE jsonb_array_length($6::jsonb) BETWEEN 1 AND 1000
 AND NOT EXISTS(SELECT 1 FROM exchange.batches WHERE batch_id=$1)
 AND NOT EXISTS(SELECT 1 FROM input i WHERE
  (i.r->>'global_sequence')::bigint<>$5+i.n OR (i.r->>'fence_epoch')::bigint<>$4
  OR i.r->>'event_id'<>i.f->>'event_id'
  OR i.r->>'global_sequence'<>i.f->>'global_sequence'
  OR i.r->>'fence_epoch'<>i.f->>'fence_epoch'
  OR i.r->>'committed_at'<>i.f->>'committed_at')
 AND NOT EXISTS(SELECT 1 FROM input i
  CROSS JOIN LATERAL jsonb_array_elements(i.r->'balances') a(value)
  CROSS JOIN LATERAL jsonb_array_elements(a.value->'balances') b(value)
  WHERE (b.value->>'available')::numeric<0 OR (b.value->>'reserved_orders')::numeric<0
  OR (b.value->>'reserved_withdrawals')::numeric<0 OR (b.value->>'total')::numeric<>
   (b.value->>'available')::numeric+(b.value->>'reserved_orders')::numeric+
   (b.value->>'reserved_withdrawals')::numeric)
 AND NOT EXISTS(SELECT 1 FROM input i
  CROSS JOIN LATERAL jsonb_array_elements(i.r->'ledger_entries') e(value)
  GROUP BY i.n,e.value->>'transaction_id',e.value->>'asset'
  HAVING sum((e.value->>'delta')::numeric)<>0)
), saved AS (
 INSERT INTO exchange.journal
 SELECT $5+i.n,(i.r->>'event_id')::uuid,$4,(i.r->>'committed_at')::timestamptz,
  (i.r->>'actor_account_id')::uuid,i.r->>'command_scope',
  decode(i.r->>'idempotency_key_hash','hex'),decode(i.r->>'request_digest','hex'),
  CASE WHEN i.r->>'command_kind'='place' THEN (i.r#>>'{command_payload,client_order_id}')::uuid END,i.r
 FROM input i CROSS JOIN valid RETURNING *
), feed AS (
 INSERT INTO exchange.feed_event
 SELECT j.global_sequence,j.event_id,j.fence_epoch,j.committed_at,i.f
 FROM saved j JOIN input i ON (i.r->>'event_id')::uuid=j.event_id RETURNING global_sequence
), effects AS (
 INSERT INTO exchange.wallet_effect
 SELECT (j.record#>>'{command_payload,transfer_id}')::uuid,j.record->>'command_kind',
  (j.record#>>'{command_payload,account_id}')::uuid,j.event_id,j.global_sequence,j.fence_epoch,
  j.request_digest,j.record->'command_payload',j.record->'result'
 FROM saved j WHERE j.operation='wallet' RETURNING sequence
), admin_answers AS (
 INSERT INTO exchange.admin_result
 SELECT actor_account_id,idempotency_key_hash,request_digest,event_id,global_sequence,record->'result'
 FROM saved WHERE operation='admin' RETURNING sequence
), moved AS (
 UPDATE exchange.writer SET last_sequence=$5+(SELECT count(*) FROM saved)
 WHERE singleton AND EXISTS(SELECT 1 FROM valid)
 AND (SELECT count(*) FROM feed)=(SELECT count(*) FROM input) RETURNING last_sequence
), receipt AS (
 INSERT INTO exchange.batches
 SELECT $1,$2,$4,$5+1,last_sequence FROM moved RETURNING *
)
SELECT batch_id,first_sequence,last_sequence FROM receipt
UNION ALL SELECT batch_id,first_sequence,last_sequence FROM exchange.batches
 WHERE batch_id=$1 AND digest=$2 AND epoch=$4
 AND EXISTS(SELECT 1 FROM exchange.writer WHERE singleton AND epoch=$4 AND owner_id=$3);
-- Должна вернуться ровно одна квитанция. Нет строки: ROLLBACK, сверка эпохи/ключа,
-- ошибка 409 для иного содержимого либо 503 при утрате права записи. Затем COMMIT.
COMMIT;
-- Условия wallet проверяются тем же ведущим до AppendBatch: ReserveWithdrawal требует
-- неиспользованного assertion_id; для CommitSignedWithdrawal нужен действующий резерв.
-- Для SettleWithdrawal сверяют tx_hash и проверяют, что комиссия не превышает резерв.
-- ReleaseWithdrawal
-- разрешён только до подписи. CreditDeposit сверяет сеть/tx_hash/output_index.
-- Уникальные ключи wallet_effect сохраняют решения после очистки journal.

-- 3b. WaitReplica. Только новым запросом ПОСЛЕ успешного COMMIT подписанной записи.
-- Номер записи ($1), текущая эпоха ($2), event_id ($3), действующий владелец ($4).
-- Сервис проверяет system_id/timeline удалённой БД по защищённому служебному
-- соединению. Конфигурация writer задаётся после этой проверки.
-- Нельзя брать LSN до COMMIT или использовать ACK читателя вместо flush_lsn.
PREPARE wait_replica(bigint,bigint,uuid,uuid) AS
WITH target AS MATERIALIZED (
 SELECT e.*,w.replica_region,w.epoch AS verified_epoch,w.replica_application,
  w.replica_user,w.replica_addr,w.replica_cert_dn,
  pg_current_wal_insert_lsn() AS signed_commit_lsn
 FROM exchange.wallet_effect e CROSS JOIN exchange.writer w
 WHERE e.sequence=$1 AND e.event_id=$3 AND e.kind='CommitSignedWithdrawal'
 AND w.singleton AND w.epoch=$2 AND w.owner_id=$4 AND NOT pg_is_in_recovery()
 AND w.replica_region<>w.active_region AND w.replica_epoch=w.epoch
 AND w.replica_system_id=w.system_id AND w.replica_timeline=w.timeline
)
SELECT t.event_id,t.sequence,t.fence_epoch,t.verified_epoch AS replica_verified_epoch,
 t.replica_region,t.signed_commit_lsn::text,r.flush_lsn::text AS replica_flush_lsn,
 t.payload->>'tx_hash' AS tx_hash
FROM target t JOIN pg_stat_replication r ON r.application_name=t.replica_application
 AND r.usename::text=t.replica_user AND r.client_addr=t.replica_addr
JOIN pg_stat_ssl s ON s.pid=r.pid AND s.ssl AND s.client_dn=t.replica_cert_dn
WHERE r.state='streaming' AND r.flush_lsn>=t.signed_commit_lsn;
-- Нет строки: отправка запрещена; до 1 с повторяется только эта проверка.
-- После таймаута 503/504. Повтор ищет тот же event_id и те же байты, затем проверяет
-- копию при нынешнем ведущем, даже если исходная эпоха другая. После перехода
-- в Сингапур для отправки всё равно нужна отдельная региональная копия.
-- Перед подтверждением денежной команды: лаг <800 мс, наблюдение не старше 100 мс,
-- время до ответа с погрешностью часов <=100 мс. Проверяется сохранение текущего
-- журнала в другом регионе. Позиции для удаления старых событий этого не доказывают.

-- 24a. ReadJournal. Токийский резерв: имя ($1), позиция чтения ($2), применено ($3),
-- сохранено в архиве аудита ($4), предел ($5), эпоха источника ($6).
-- В одной транзакции позиции только растут; архивная позиция может отставать.
BEGIN;
PREPARE warm_ack(text,bigint,bigint,bigint,integer,bigint) AS
UPDATE exchange.consumer_cursor SET sequence=GREATEST(sequence,$3),updated_at=now()
 WHERE consumer_id=$1 AND $1 IN('tokyo-warm-1','tokyo-warm-2') AND source_epoch=$6 AND $3<=$2
 AND $3<=(SELECT last_sequence FROM exchange.writer WHERE singleton AND epoch=$6)
 RETURNING sequence;
PREPARE audit_ack(text,bigint,bigint,bigint,integer,bigint) AS
UPDATE exchange.consumer_cursor SET sequence=GREATEST(sequence,$4),updated_at=now()
 WHERE consumer_id='tokyo-audit' AND $1='tokyo-warm-1' AND source_epoch=$6
 AND $4<=$3 RETURNING sequence;
-- Первый UPDATE возвращает одну строку. Второй выполняется только для tokyo-warm-1,
-- который сохраняет аудит; другой резерв не подтверждает чужую архивную позицию.
PREPARE warm_read(text,bigint,bigint,bigint,integer,bigint) AS
SELECT global_sequence,event_id,fence_epoch,record FROM exchange.journal
 WHERE global_sequence>$2 ORDER BY global_sequence LIMIT LEAST($5,1000);
COMMIT;
-- 25. ReadJournal. Три резерва Сингапура читают местную резервную копию БД. Здесь только SELECT.
-- Позиция ($1), предел ($2). Курсор передаётся первичному серверу отдельно по 24b.
SELECT global_sequence,event_id,fence_epoch,record FROM exchange.journal
 WHERE global_sequence>$1 ORDER BY global_sequence LIMIT LEAST($2,1000);

-- 4a. ReadJournal. Местная очищенная лента: позиция ($1), предел ($2).
SELECT global_sequence,event_id,fence_epoch,feed_payload FROM exchange.feed_event
 WHERE global_sequence>$1 ORDER BY global_sequence LIMIT LEAST($2,1000);

-- 3d. ReadCheckpoint. Вид ($1), закреплённый ID ($2, NULL на первой части), часть ($3).
-- Следующие части всегда запрашиваются с полученным checkpoint_id.
WITH chosen AS (SELECT * FROM exchange.checkpoint_manifest
 WHERE kind=$1 AND ($2::uuid IS NULL OR checkpoint_id=$2) ORDER BY sequence DESC LIMIT 1)
SELECT p.* FROM exchange.checkpoint p JOIN chosen m USING(checkpoint_id) WHERE p.part_no=$3;
-- 4b. ReadCheckpoint. Только публичный seed: ID ($1, NULL на первой части), часть ($2).
WITH chosen AS (SELECT * FROM exchange.public_seed_manifest
 WHERE $1::uuid IS NULL OR checkpoint_id=$1 ORDER BY sequence DESC LIMIT 1)
SELECT p.* FROM exchange.public_seed p JOIN chosen m USING(checkpoint_id) WHERE p.part_no=$2;

-- 3e, 3f. SaveCheckpoint. Один вызов сохраняет часть и, если комплект готов,
-- публикует снимок. ID ($1), вид ($2), версия ($3), часть ($4), всего ($5), SHA-256 ($6),
-- байты ($7), текущая эпоха ($8), владелец ($9). Для feed допускается только одна часть.
WITH locked AS MATERIALIZED (
 SELECT * FROM exchange.writer WHERE singleton AND epoch=$8 AND owner_id=$9 FOR UPDATE
), part AS (
 INSERT INTO exchange.checkpoint(checkpoint_id,kind,sequence,part_no,total_parts,sha256,payload)
 SELECT $1,$2,$3,$4,$5,$6,$7 FROM locked
 WHERE $3<=last_sequence AND digest($7::bytea,'sha256')=$6
 AND ($2='financial' OR ($2='feed' AND $4=0 AND $5=1))
 AND NOT EXISTS(SELECT 1 FROM exchange.checkpoint WHERE checkpoint_id=$1
  AND (kind<>$2 OR sequence<>$3 OR total_parts<>$5))
 ON CONFLICT(checkpoint_id,part_no) DO UPDATE SET sha256=exchange.checkpoint.sha256
 WHERE exchange.checkpoint.sha256=EXCLUDED.sha256 AND exchange.checkpoint.payload=EXCLUDED.payload
 RETURNING *
), all_parts AS MATERIALIZED (
 SELECT checkpoint_id,kind,sequence,part_no,total_parts,sha256
 FROM exchange.checkpoint WHERE checkpoint_id=$1 AND part_no<>$4
 UNION ALL SELECT checkpoint_id,kind,sequence,part_no,total_parts,sha256 FROM part
), ready AS (
 INSERT INTO exchange.checkpoint_manifest(checkpoint_id,kind,sequence,total_parts)
 SELECT $1,$2,$3,$5 WHERE EXISTS(SELECT 1 FROM part)
 AND (SELECT count(*) FROM all_parts)=$5
 AND NOT EXISTS(SELECT 1 FROM all_parts WHERE kind<>$2 OR sequence<>$3 OR total_parts<>$5
  OR part_no<0 OR part_no>=$5 OR octet_length(sha256)<>32)
 ON CONFLICT(checkpoint_id) DO NOTHING RETURNING *
), seed AS (
 INSERT INTO exchange.public_seed
 SELECT p.checkpoint_id,p.part_no,p.total_parts,p.sequence,p.sha256,p.payload
 FROM part p JOIN ready m USING(checkpoint_id) WHERE p.kind='feed'
 ON CONFLICT(checkpoint_id,part_no) DO NOTHING RETURNING checkpoint_id
), seed_manifest AS (
 INSERT INTO exchange.public_seed_manifest
 SELECT checkpoint_id,sequence,total_parts,published_at FROM ready
 WHERE kind='feed' AND EXISTS(SELECT 1 FROM seed)
 ON CONFLICT(checkpoint_id) DO NOTHING RETURNING checkpoint_id
)
SELECT p.checkpoint_id,p.part_no,
 (EXISTS(SELECT 1 FROM ready) OR EXISTS(SELECT 1 FROM exchange.checkpoint_manifest m
  WHERE m.checkpoint_id=p.checkpoint_id)) AS published FROM part p;
-- Нет строки: конфликт части, неверная сумма или утрачено право записи; успеха нет.
-- Сумма каждой неизменяемой части проверена при её записи; весь снимок заново не читается.

-- 24b. AcknowledgeWarmCursor. Эпоха ($1), применено ($2), локально сохранено ($3),
-- имя резервного процесса ($4). У каждого из трёх процессов своя позиция.
UPDATE exchange.consumer_cursor c SET sequence=GREATEST(c.sequence,$2),updated_at=now()
 FROM exchange.writer w WHERE c.consumer_id=$4 AND c.source_epoch=$1
 AND $4 IN('singapore-warm-1','singapore-warm-2','singapore-warm-3')
 AND w.singleton AND w.epoch=$1 AND $2<=$3 AND $3<=w.last_sequence RETURNING c.sequence;
-- Удаление выполняет администратор: только записи старше 7 суток, покрытые снимком
-- и ВСЕМИ обязательными курсорами, в том числе tokyo-audit и read-api.
-- Блокировка одного читателя увеличивает срок хранения, а не пропускает его.
WITH cut AS (SELECT LEAST((SELECT min(sequence) FROM exchange.consumer_cursor),
 (SELECT max(sequence) FROM exchange.checkpoint_manifest WHERE kind='financial')) n)
DELETE FROM exchange.journal j USING cut
 WHERE j.committed_at<now()-interval '7 days' AND j.global_sequence<=cut.n;
DELETE FROM exchange.batches b WHERE NOT EXISTS(SELECT 1 FROM exchange.journal j
 WHERE j.global_sequence BETWEEN b.first_sequence AND b.last_sequence);
DELETE FROM exchange.feed_event WHERE committed_at<now()-interval '7 days'
 AND global_sequence<=(SELECT max(sequence) FROM exchange.public_seed_manifest);

-- 27. ReadProjectionEvents. Только очищенная проекция, без доступа к record.
CREATE VIEW exchange.projection_event AS
SELECT global_sequence,event_id,fence_epoch,jsonb_build_object(
 'schema_version',1,'event_id',event_id::text,'global_sequence',global_sequence::text,
 'fence_epoch',fence_epoch::text,'committed_at',record->'committed_at',
 'balances',record->'balances','orders',record->'orders','fills',record->'fills') AS payload
FROM exchange.journal;
-- Прочитано после ($1), меньшая сохранённая позиция портфеля и каталога ($2),
-- предел ($3), эпоха ($4).
WITH ack AS (
 UPDATE exchange.consumer_cursor c SET sequence=GREATEST(c.sequence,$2),updated_at=now()
 FROM exchange.writer w WHERE c.consumer_id='read-api' AND c.source_epoch=$4
 AND w.singleton AND w.epoch=$4 AND $2<=$1 AND $1<=w.last_sequence RETURNING c.sequence
)
SELECT p.* FROM exchange.projection_event p WHERE p.global_sequence>$1
 AND EXISTS(SELECT 1 FROM ack) ORDER BY p.global_sequence LIMIT LEAST($3,1000);
-- Роль projection_source читает только view. Приватные ключи, подписи, адреса,
-- исходные команды и ledger_entries не входят в ProjectionEvent.

-- 29. Региональная лента. Таблицы приёмника имеют ровно эти очищенные колонки.
-- В пяти регионах разрешены обезличенные account_updates; рассылка проверяет account_id
-- из токена перед выдачей клиенту. Банковских данных, IP, KYC и подписей здесь нет.
CREATE PUBLICATION regional_feed FOR TABLE
 exchange.feed_event(global_sequence,event_id,fence_epoch,committed_at,feed_payload),
 exchange.public_seed(checkpoint_id,part_no,total_parts,sequence,sha256,payload),
 exchange.public_seed_manifest(checkpoint_id,sequence,total_parts,published_at);
-- 28. В Сингапур передаётся WAL финансового кластера. Чтение доступно резерву ядра.
GRANT USAGE ON SCHEMA exchange TO trading_writer,trading_warm,feed_reader,projection_source;
GRANT SELECT ON exchange.writer,exchange.journal,exchange.wallet_effect,exchange.batches,exchange.admin_result,
 exchange.checkpoint,exchange.checkpoint_manifest,exchange.feed_event,
 exchange.public_seed,exchange.public_seed_manifest TO trading_writer;
GRANT INSERT ON exchange.journal,exchange.feed_event,exchange.wallet_effect,exchange.batches,exchange.admin_result,
 exchange.checkpoint,exchange.checkpoint_manifest,exchange.public_seed,exchange.public_seed_manifest TO trading_writer;
GRANT UPDATE(last_sequence) ON exchange.writer TO trading_writer;
GRANT UPDATE(sha256) ON exchange.checkpoint TO trading_writer;
GRANT SELECT ON exchange.consumer_cursor,exchange.writer TO trading_warm,projection_source;
GRANT UPDATE(sequence,updated_at) ON exchange.consumer_cursor TO trading_warm,projection_source;
GRANT SELECT ON exchange.journal,exchange.checkpoint,exchange.checkpoint_manifest TO trading_warm;
GRANT SELECT ON exchange.feed_event,exchange.public_seed,exchange.public_seed_manifest TO feed_reader;
GRANT SELECT ON exchange.projection_event TO projection_source;
-- WaitReplica выполняется защищённым соединением ядра с pg_read_all_stats.
-- Этот доступ не выдаётся клиентскому чтению.
GRANT pg_read_all_stats TO trading_writer;

-- Кошелёк: отдельная схема FIN, роль не читает и не меняет торговый журнал.
CREATE TABLE wallet.address (
 account_id uuid NOT NULL,network text NOT NULL,address text NOT NULL,
 address_id uuid NOT NULL UNIQUE,PRIMARY KEY(account_id,network),UNIQUE(network,address)
);
CREATE TABLE wallet.transfer (
 transfer_id uuid PRIMARY KEY,account_id uuid NOT NULL,network text NOT NULL,asset text NOT NULL,
 kind text NOT NULL CHECK(kind IN('deposit','withdrawal')),
 client_key_hash bytea NOT NULL,request_digest bytea NOT NULL,
 amount numeric(78,18) NOT NULL CHECK(amount>0),fee numeric(78,18) NOT NULL DEFAULT 0 CHECK(fee>=0),
 destination_ciphertext bytea NOT NULL,memo_ciphertext bytea NOT NULL,
 whitelist_entry_id text,authorization_assertion_id uuid,economic_digest bytea,
 state text NOT NULL CHECK(state IN('requested','reserved','review','prepared','signed',
  'broadcast','confirmed','credited','rejected','released')),
 version bigint NOT NULL DEFAULT 0,lease_owner uuid,lease_epoch bigint NOT NULL DEFAULT 0,
 lease_until timestamptz,unsigned_payload bytea,unsigned_digest bytea,signed_bytes bytea,
 tx_hash text,output_index integer,core_sequence bigint,decision jsonb,
 CHECK(kind='withdrawal' OR (tx_hash IS NOT NULL AND output_index>=0)),
 CHECK(state NOT IN('signed','broadcast') OR (signed_bytes IS NOT NULL AND tx_hash IS NOT NULL)),
 UNIQUE(account_id,kind,client_key_hash),UNIQUE(network,tx_hash,output_index)
);
CREATE INDEX wallet_work ON wallet.transfer(state,lease_until);
CREATE UNIQUE INDEX wallet_withdrawal_tx ON wallet.transfer(network,tx_hash)
 WHERE kind='withdrawal' AND tx_hash IS NOT NULL;
CREATE TABLE wallet.request_result (
 account_id uuid NOT NULL,operation text NOT NULL,key_hash bytea NOT NULL,
 request_digest bytea NOT NULL,result jsonb NOT NULL,PRIMARY KEY(account_id,operation,key_hash)
);
CREATE TABLE wallet.deposit (
 network text,tx_hash text,output_index integer,transfer_id uuid UNIQUE NOT NULL REFERENCES wallet.transfer,
 PRIMARY KEY(network,tx_hash,output_index)
);
CREATE TABLE wallet.nonce (
 network text,signer text,nonce numeric(78,0),transfer_id uuid UNIQUE NOT NULL REFERENCES wallet.transfer,
 PRIMARY KEY(network,signer,nonce)
);
CREATE TABLE wallet.utxo (
 network text,tx_hash text,output_index integer,transfer_id uuid NOT NULL REFERENCES wallet.transfer,
 PRIMARY KEY(network,tx_hash,output_index)
);
CREATE INDEX wallet_utxo_transfer ON wallet.utxo(transfer_id);

-- 16. WalletStep. Адрес: счёт из токена ($1), сеть ($2), проверенный адрес ($3), ID ($4).
-- Если адрес уже существует, возвращается он. Актив из запроса должен принадлежать сети.
SELECT address_id,network,address FROM wallet.address WHERE account_id=$1 AND network=$2;
INSERT INTO wallet.address(account_id,network,address,address_id) VALUES($1,$2,$3,$4)
ON CONFLICT(account_id,network) DO UPDATE SET address=wallet.address.address RETURNING *;
-- Статус: счёт из токена ($1), transfer_id ($2), без подписанных байтов в клиентском ответе.
SELECT transfer_id,kind,network,asset,amount::text,fee::text,
 CASE state WHEN 'requested' THEN 'reserved' WHEN 'review' THEN 'pending_review'
 WHEN 'prepared' THEN 'approved' WHEN 'credited' THEN 'confirmed'
 WHEN 'released' THEN 'rejected' ELSE state END AS status,
 tx_hash,COALESCE(core_sequence,0)::text AS sequence
 FROM wallet.transfer WHERE account_id=$1 AND transfer_id=$2;
-- Повтор клиента: счёт ($1), операция ($2), хеш ключа ($3). Сравнить request_digest.
SELECT request_digest,result FROM wallet.request_result
 WHERE account_id=$1 AND operation=$2 AND key_hash=$3;

-- 16. WalletStep, создать вывод. ID ($1), счёт ($2), сеть ($3), актив ($4), ключ ($5),
-- хеш параметров перевода ($6), сумма ($7), комиссия ($8), зашифрованные адрес/memo
-- ($9,$10), запись разрешённого адреса ($11), assertion_id ($12), economic_digest ($13).
-- При проверке повтора учитываем memo. Подтверждение может измениться.
INSERT INTO wallet.transfer(transfer_id,account_id,network,asset,kind,client_key_hash,request_digest,
 amount,fee,destination_ciphertext,memo_ciphertext,whitelist_entry_id,authorization_assertion_id,economic_digest,state)
VALUES($1,$2,$3,$4,'withdrawal',$5,$6,$7,$8,$9,$10,$11,$12,$13,'requested')
ON CONFLICT(account_id,kind,client_key_hash) DO UPDATE SET version=wallet.transfer.version
 WHERE wallet.transfer.request_digest=EXCLUDED.request_digest RETURNING *;
-- Нет строки: другой запрос с прежним ключом, 409. Прежний ID не заменяется новым.
-- Затем ReserveWithdrawal по 18a. Только после ответа ядра сохраняется резерв:
-- ID ($1), ожидаемая версия ($2), номер подтверждённой команды ($3).
BEGIN;
UPDATE wallet.transfer SET state='reserved',core_sequence=$3,version=version+1
 WHERE transfer_id=$1 AND version=$2 AND state='requested' RETURNING *;
-- Результат ответа клиенту сохраняется вместе с этим UPDATE в той же транзакции:
-- счёт ($1), операция ($2), ключ ($3), digest ($4), ответ ($5).
INSERT INTO wallet.request_result VALUES($1,$2,$3,$4,$5)
ON CONFLICT(account_id,operation,key_hash) DO UPDATE SET result=wallet.request_result.result
 WHERE wallet.request_result.request_digest=EXCLUDED.request_digest RETURNING result;
COMMIT;
-- Тот же INSERT результата используется и для getAddress в его транзакции.

-- 16. WalletStep, обнаружить пополнение. ID ($1), счёт ($2), сеть ($3), актив ($4),
-- tx_hash ($5), выход ($6), сумма ($7), digest ($8), зашифрованный адрес/memo ($9,$10).
-- Повтор того же выхода обязан иметь те же счёт, актив, сумму и digest.
-- Поиск выхода перед созданием записи: сеть ($1), tx_hash ($2), номер выхода ($3).
SELECT d.transfer_id,t.account_id,t.asset,t.amount,t.request_digest,t.state
FROM wallet.deposit d JOIN wallet.transfer t USING(transfer_id)
WHERE d.network=$1 AND d.tx_hash=$2 AND d.output_index=$3;
BEGIN;
INSERT INTO wallet.transfer(transfer_id,account_id,network,asset,kind,client_key_hash,request_digest,
 amount,destination_ciphertext,memo_ciphertext,state,tx_hash,output_index)
VALUES($1,$2,$3,$4,'deposit',$8,$8,$7,$9,$10,'confirmed',$5,$6)
ON CONFLICT(network,tx_hash,output_index) DO UPDATE SET version=wallet.transfer.version
 WHERE wallet.transfer.account_id=EXCLUDED.account_id AND wallet.transfer.asset=EXCLUDED.asset
 AND wallet.transfer.amount=EXCLUDED.amount AND wallet.transfer.request_digest=EXCLUDED.request_digest
RETURNING transfer_id;
-- Для INSERT ниже используется возвращённый transfer_id, в том числе при повторе.
PREPARE deposit_mapping(uuid,uuid,text,text,text,integer,numeric,bytea,bytea,bytea) AS
INSERT INTO wallet.deposit(network,tx_hash,output_index,transfer_id)
SELECT network,tx_hash,output_index,transfer_id FROM wallet.transfer
WHERE network=$3 AND tx_hash=$5 AND output_index=$6 AND account_id=$2 AND request_digest=$8
ON CONFLICT(network,tx_hash,output_index) DO NOTHING;
COMMIT;
-- После CreditDeposit по 18a: ID ($1), ожидаемая версия ($2), номер зачисления ($3).
UPDATE wallet.transfer SET state='credited',core_sequence=$3,version=version+1
 WHERE transfer_id=$1 AND kind='deposit' AND state='confirmed' AND version=$2 RETURNING *;

-- 16. WalletStep, решение и подготовка подписи. Сетевые вызовы выполняются вне транзакции.
-- При ручной проверке: ID ($1), версия ($2), решение ($3). Следующая подготовка ждёт
-- одобрения по 18c; отказ снимает резерв через ReleaseWithdrawal, затем даёт rejected.
UPDATE wallet.transfer SET decision=$3,state='review',version=version+1
 WHERE transfer_id=$1 AND version=$2 AND state='reserved'
 AND $3->>'decision'='pending_review' RETURNING *;
-- ID ($1), версия ($2), решение ядра ($3), байты транзакции до подписи ($4), их SHA-256 ($5),
-- исполнитель ($6), конец аренды ($7), вид nonce/utxo ($8), сеть ($9), отправитель ($10),
-- nonce ($11), JSON-входы UTXO ($12: [{tx_hash,output_index}]).
BEGIN;
SELECT * FROM wallet.transfer WHERE transfer_id=$1 FOR UPDATE;
-- Если подпись/подготовленные байты уже есть, сверить их и продолжить прежнюю операцию.
PREPARE prepare_withdrawal(uuid,bigint,jsonb,bytea,bytea,uuid,timestamptz,text,text,text,numeric,jsonb) AS
UPDATE wallet.transfer SET decision=$3,unsigned_payload=$4,unsigned_digest=$5,
 state='prepared',lease_owner=$6,lease_epoch=lease_epoch+1,lease_until=$7,version=version+1
WHERE transfer_id=$1 AND version=$2 AND state IN('reserved','review')
 AND signed_bytes IS NULL AND unsigned_payload IS NULL AND network=$9
 AND digest($4::bytea,'sha256')=$5 AND $3->>'decision'='approved'
RETURNING version,lease_epoch;
-- Одна строка обязательна. Решение проверено по transfer_id, policy_version, сроку
-- и fence_epoch текущего ядра; неизвестный/устаревший результат отправляет на сверку.
PREPARE reserve_nonce(uuid,bigint,jsonb,bytea,bytea,uuid,timestamptz,text,text,text,numeric,jsonb) AS
INSERT INTO wallet.nonce(network,signer,nonce,transfer_id)
 SELECT $9,$10,$11,$1 WHERE $8='nonce';
PREPARE reserve_utxo(uuid,bigint,jsonb,bytea,bytea,uuid,timestamptz,text,text,text,numeric,jsonb) AS
INSERT INTO wallet.utxo(network,tx_hash,output_index,transfer_id)
 SELECT $9,x.tx_hash,x.output_index,$1 FROM jsonb_to_recordset($12::jsonb) x(tx_hash text,output_index integer)
 WHERE $8='utxo';
-- Ключ закрепляет nonce/UTXO за одним выводом. При конфликте откатывается всё.
-- Успех требует одного nonce или непустых UTXO, покрывающих сумму и комиссию.
COMMIT;
-- Первая попытка 7 SignWithdrawal разрешена только как продолжение подтверждённой
-- новой подготовки. Повторный SELECT prepared не разрешает подписывать снова:
-- попытка уже могла начаться, даже если подписанные байты ещё не записаны.
-- Для сверки: ID ($1), исполнитель ($2), эпоха аренды ($3).
SELECT transfer_id,network,unsigned_payload,unsigned_digest FROM wallet.transfer
WHERE transfer_id=$1 AND state='prepared' AND lease_owner=$2 AND lease_epoch=$3
 AND lease_until>now() AND signed_bytes IS NULL;
-- Результат 7: ID ($1), исполнитель ($2), эпоха ($3), signed bytes ($4), tx_hash ($5).
UPDATE wallet.transfer SET signed_bytes=$4,tx_hash=$5,state='signed',version=version+1
WHERE transfer_id=$1 AND state='prepared' AND lease_owner=$2 AND lease_epoch=$3
 AND lease_until>now() AND signed_bytes IS NULL RETURNING *;
-- Если ответ подписи/UPDATE потерян: сначала прочитать прежний статус, у модуля подписи
-- сверить прежний transfer_id и unsigned_digest. Истёкшая аренда сама по себе не разрешает
-- повторную подпись. При неизвестном результате вывод останавливается.
-- Восстановление сверяет wallet.transfer с финансовой записью CommitSignedWithdrawal
-- через ядро. Уже подписанные байты, tx_hash, nonce/UTXO и ключ клиента не изменяются.
SELECT state,version,lease_owner,lease_epoch,unsigned_digest,signed_bytes,tx_hash,core_sequence
 FROM wallet.transfer WHERE transfer_id=$1;
SELECT network,signer,nonce FROM wallet.nonce WHERE transfer_id=$1;
SELECT network,tx_hash,output_index FROM wallet.utxo WHERE transfer_id=$1;
-- Затем 18b CommitSignedWithdrawal и 3b WaitReplica. Только их подтверждённый результат
-- разрешает 5b BroadcastSignedTransaction тех же signed_bytes. После обрыва сначала 5c GetReceipt;
-- повторная отправка допустима только для прежних байтов и хеша после сверки.
-- После отправки: signed -> broadcast, номер ($5) берётся из подтверждённого 18b.
-- После подтверждения сети и SettleWithdrawal: broadcast -> confirmed, номер ($5)
-- относится уже к окончательному списанию. ID ($1), версия ($2), прежний tx_hash ($3),
-- новое состояние ($4). Состояние и номер обновляются вместе одним WalletStep.
UPDATE wallet.transfer SET state=$4,core_sequence=$5,version=version+1
WHERE transfer_id=$1 AND version=$2 AND tx_hash=$3 AND signed_bytes IS NOT NULL
 AND ((state='signed' AND $4='broadcast') OR (state='broadcast' AND $4='confirmed')) RETURNING *;
-- Отказ ДО подписи: ID ($1), версия ($2), номер ReleaseWithdrawal из ядра ($3).
UPDATE wallet.transfer SET state='released',core_sequence=$3,version=version+1
WHERE transfer_id=$1 AND version=$2 AND state IN('requested','reserved','review')
 AND unsigned_payload IS NULL AND signed_bytes IS NULL RETURNING *;
GRANT USAGE ON SCHEMA wallet TO wallet_worker;
GRANT SELECT,INSERT ON ALL TABLES IN SCHEMA wallet TO wallet_worker;
GRANT UPDATE ON wallet.transfer TO wallet_worker;
GRANT UPDATE(address) ON wallet.address TO wallet_worker;
GRANT UPDATE(result) ON wallet.request_result TO wallet_worker;
-- wallet_worker не получает прав на exchange.*. Запись денег идёт только по 18 через ядро.

-- READ: один экземпляр БД для портфеля и истории. Персональных и подписанных данных нет.
CREATE EXTENSION IF NOT EXISTS pgcrypto;
CREATE SCHEMA exchange;
CREATE ROLE read_projector NOLOGIN;
CREATE ROLE read_api NOLOGIN;
CREATE ROLE public_history_reader NOLOGIN;
REVOKE ALL ON SCHEMA exchange FROM PUBLIC;
CREATE TABLE exchange.history (
 event_id uuid PRIMARY KEY,sequence bigint NOT NULL UNIQUE,committed_at timestamptz NOT NULL,
 pairs text[] NOT NULL,accounts uuid[] NOT NULL,fills jsonb NOT NULL,orders jsonb NOT NULL,
 source_epoch bigint NOT NULL,executed_span tstzrange,payload_digest bytea NOT NULL
);
CREATE INDEX history_time ON exchange.history(committed_at,sequence);
CREATE INDEX history_execution_span ON exchange.history USING gist(executed_span)
 WHERE executed_span IS NOT NULL;
CREATE INDEX history_pairs ON exchange.history USING gin(pairs);
CREATE INDEX history_accounts ON exchange.history USING gin(accounts);
CREATE TABLE exchange.public_trade (
 trade_id uuid PRIMARY KEY,pair text NOT NULL,price numeric NOT NULL,quantity numeric NOT NULL,
 executed_at timestamptz NOT NULL,sequence bigint NOT NULL,source_epoch bigint NOT NULL
);
CREATE INDEX public_trade_page ON exchange.public_trade(pair,executed_at,sequence,trade_id);
CREATE TABLE exchange.candles (
 pair text NOT NULL,candle_interval text NOT NULL
 CHECK(candle_interval IN('1m','5m','15m','1h','4h','1d','1w','1M')),
 bucket_start timestamptz NOT NULL,open numeric NOT NULL,high numeric NOT NULL,
 low numeric NOT NULL,close numeric NOT NULL,volume numeric NOT NULL CHECK(volume>=0),
 version bigint NOT NULL,closed boolean NOT NULL,
 PRIMARY KEY(pair,candle_interval,bucket_start),
 CHECK(low<=open AND low<=close AND high>=open AND high>=close AND low<=high)
);
CREATE TABLE exchange.archive_catalog (
 page_id text PRIMARY KEY,kind text NOT NULL,account_id uuid,pair text NOT NULL,
 candle_interval text NOT NULL DEFAULT '',from_time timestamptz NOT NULL,to_time timestamptz NOT NULL,
 object_key text NOT NULL,object_version text NOT NULL,byte_offset bigint NOT NULL,
 byte_length integer NOT NULL CHECK(byte_length BETWEEN 1 AND 200000),
 sha256 bytea NOT NULL CHECK(octet_length(sha256)=32),
 first_sequence bigint NOT NULL,last_sequence bigint NOT NULL,
 CHECK(from_time<to_time AND first_sequence<=last_sequence AND byte_offset>=0)
);
CREATE INDEX catalog_lookup ON exchange.archive_catalog
 (kind,account_id,pair,candle_interval,first_sequence,page_id);
CREATE TABLE exchange.archive_registration (
 after_sequence bigint PRIMARY KEY,through_sequence bigint NOT NULL UNIQUE,
 pages_digest bytea NOT NULL CHECK(octet_length(pages_digest)=32),source_epoch bigint NOT NULL
);
CREATE TABLE exchange.watermark (
 kind text PRIMARY KEY,sequence bigint NOT NULL DEFAULT 0,source_epoch bigint NOT NULL
);
-- Эпоха ($1) берётся из подтверждённого источника при создании/восстановлении READ.
-- После смены финансовой истории READ пересобирается до её сохранённого номера;
-- простая замена source_epoch поверх утраченных операций недопустима.
INSERT INTO exchange.watermark VALUES('model',0,$1),('catalog',0,$1);
CREATE TABLE exchange.portfolio_balance (
 account_id uuid NOT NULL,asset text NOT NULL,total numeric NOT NULL,
 available numeric NOT NULL CHECK(available>=0),reserved_orders numeric NOT NULL CHECK(reserved_orders>=0),
 reserved_withdrawals numeric NOT NULL CHECK(reserved_withdrawals>=0),sequence bigint NOT NULL,
 PRIMARY KEY(account_id,asset),CHECK(total=available+reserved_orders+reserved_withdrawals)
);
CREATE TABLE exchange.portfolio_order (
 account_id uuid NOT NULL,order_id uuid NOT NULL,status text NOT NULL,body jsonb NOT NULL,
 sequence bigint NOT NULL,PRIMARY KEY(account_id,order_id)
);
CREATE INDEX portfolio_open ON exchange.portfolio_order(account_id,order_id)
 WHERE status IN('new','partially_filled');

-- 15a. QueryPortfolio. Счёт ($1) из токена, минимальная версия ($2), последний order_id
-- ($3; NULL для первой страницы), предел ($4), ожидаемая эпоха ($5; NULL при старте),
-- вид portfolio/orders/all ($6). Один запрос читает всё из одного снимка.
-- Перед SELECT сервис ждёт уведомление об обновлении портфеля о нужной версии до 200 мс.
-- SQL окончательно проверяет версию. При state=behind ответ 503 PROJECTION_BEHIND
-- без старых данных. На ожидание и одно чтение вместе отведено 220 мс.
-- epoch_changed даёт 409 HISTORY_EPOCH_CHANGED, не пустой успешный портфель.
PREPARE query_portfolio(uuid,bigint,uuid,integer,bigint,text) AS
WITH state AS MATERIALIZED (
 SELECT *,CASE WHEN $5::bigint IS NOT NULL AND source_epoch<>$5 THEN 'epoch_changed'
 WHEN sequence<$2 THEN 'behind' ELSE 'ok' END AS state
 FROM exchange.watermark WHERE kind='model'
), page AS MATERIALIZED (
 SELECT o.* FROM exchange.portfolio_order o,state s
 WHERE s.state='ok' AND $6 IN('orders','all') AND o.account_id=$1
 AND o.status IN('new','partially_filled') AND ($3::uuid IS NULL OR o.order_id>$3)
 ORDER BY o.order_id LIMIT LEAST($4,1000)+1
), shown AS (SELECT * FROM page ORDER BY order_id LIMIT LEAST($4,1000))
SELECT s.state,s.sequence::text,s.source_epoch::text AS fence_epoch,$1::uuid AS account_id,
 CASE WHEN s.state='ok' THEN COALESCE((SELECT jsonb_agg(jsonb_build_object(
  'asset',asset,'total',total::text,'available',available::text,
  'reserved_orders',reserved_orders::text,'reserved_withdrawals',reserved_withdrawals::text)
  ORDER BY asset) FROM exchange.portfolio_balance WHERE account_id=$1
  AND $6 IN('portfolio','all')),'[]'::jsonb) END AS balances,
 CASE WHEN s.state='ok' THEN COALESCE((SELECT jsonb_agg(body ORDER BY order_id) FROM shown),'[]') END AS orders,
 (SELECT count(*)>LEAST($4,1000) FROM page) AS has_more,
 (SELECT order_id FROM shown ORDER BY order_id DESC LIMIT 1) AS last_order_id
FROM state s;
-- Сервис подписывает next_cursor: владелец, фильтр, last_order_id, нижняя версия и эпоха.
-- Каждая страница показывает текущее согласованное состояние. Для фиксированного среза
-- служит queryHistory. Нет продолжения: next_cursor=null, заголовок X-Next-Cursor пуст.

-- 26a, 33a. QueryRecent. Первая страница получает общий верхний номер и эпоху.
-- Их, владельца и фильтры сервис включает в подписанный курсор всех следующих страниц.
-- Желаемая верхняя версия ($1; NULL в начале), ожидаемая эпоха ($2).
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SELECT sequence,source_epoch,CASE WHEN $2::bigint IS NOT NULL AND source_epoch<>$2
 THEN 'epoch_changed' WHEN $1::bigint>sequence THEN 'behind' ELSE 'ok' END AS state,
 COALESCE($1::bigint,sequence) AS as_of_sequence
FROM exchange.watermark WHERE kind='model';
-- Далее через параметры передаются уже проверенные as_of_sequence/эпоха.
-- Для сделок: пара ($1), счёт ($2; NULL публично), период [$3,$4),
-- курсор (sequence,trade_id) ($5,$6), предел ($7), верхняя версия ($8), эпоха ($9).
-- Для отбора по времени используем executed_at. Это момент сделки в ядре.
WITH state AS MATERIALIZED (
 SELECT * FROM exchange.watermark WHERE kind='model' AND source_epoch=$9 AND sequence>=$8
), candidates AS MATERIALIZED (
 SELECT h.sequence,h.fills FROM exchange.history h,state
 WHERE h.executed_span && tstzrange($3,$4,'[)') AND h.sequence BETWEEN $5 AND $8
 AND ($1::text IS NULL OR h.pairs@>ARRAY[$1])
 AND ($2::uuid IS NULL OR h.accounts@>ARRAY[$2])
), page AS (
 SELECT h.sequence,f.value FROM candidates h
 CROSS JOIN LATERAL jsonb_array_elements(h.fills) f(value)
 WHERE ($1::text IS NULL OR f.value->>'pair'=$1)
 AND (f.value->>'executed_at')::timestamptz >=$3 AND (f.value->>'executed_at')::timestamptz<$4
 AND ($2::uuid IS NULL OR f.value->>'maker_account_id'=$2::text OR f.value->>'taker_account_id'=$2::text)
 AND (h.sequence,(f.value->>'trade_id')::uuid)>($5,$6::uuid)
 ORDER BY h.sequence,(f.value->>'trade_id')::uuid LIMIT LEAST($7,1000)+1
)
SELECT p.sequence,CASE WHEN $2::uuid IS NULL THEN
 jsonb_build_object('trade_id',value->'trade_id','pair',value->'pair','price',value->'price',
 'quantity',value->'quantity','executed_at',value->'executed_at','sequence',value->'sequence')
 ELSE (value-'maker_account_id'-'taker_account_id'-'maker_fee'-'taker_fee') ||
 jsonb_build_object('role',CASE WHEN value->>'maker_account_id'=$2::text THEN 'maker' ELSE 'taker' END,
 'fee',CASE WHEN value->>'maker_account_id'=$2::text THEN value->'maker_fee' ELSE value->'taker_fee' END)
 END AS item FROM page p ORDER BY sequence,(value->>'trade_id')::uuid;
-- LIMIT+1 определяет продолжение; клиенту возвращается не больше limit элементов.
-- Наименьший курсор: sequence=0, trade_id=00000000-0000-0000-0000-000000000000.
-- 33a. Публичное чтение в регионе: те же пара ($1), период ($3,$4), курсор ($5,$6),
-- предел ($7), верхняя версия ($8), эпоха ($9); приватный вариант выше не вызывается.
PREPARE query_public_trades(text,uuid,timestamptz,timestamptz,bigint,uuid,integer,bigint,bigint) AS
SELECT t.trade_id,t.pair,t.price::text,t.quantity::text,t.executed_at,t.sequence::text
FROM exchange.public_trade t JOIN exchange.watermark w ON w.kind='model'
 AND w.source_epoch=$9 AND w.sequence>=$8
WHERE t.pair=$1 AND t.executed_at>=$3 AND t.executed_at<$4 AND t.sequence<=$8
 AND (t.sequence,t.trade_id)>($5,$6::uuid)
ORDER BY t.sequence,t.trade_id LIMIT LEAST($7,1000)+1;

-- Свечи: пара ($1), интервал ($2), период [$3,$4), предыдущий bucket_start ($5; NULL
-- в начале), предел ($6), верхняя версия ($7), include_current ($8), эпоха ($9).
-- Закрытая свеча неизменна. При include_current=true версия страницы актуальная,
-- фиксированный срез текущей свечи не обещается.
WITH cut AS (SELECT CASE WHEN $8 THEN sequence ELSE $7 END n FROM exchange.watermark
 WHERE kind='model' AND source_epoch=$9 AND sequence>=$7)
SELECT pair,candle_interval AS interval,bucket_start AS open_time,open::text,high::text,
 low::text,close::text,volume::text,closed,version::text AS sequence
FROM exchange.candles c,cut WHERE pair=$1 AND candle_interval=$2
 AND bucket_start>=$3 AND bucket_start<$4 AND ($5::timestamptz IS NULL OR bucket_start>$5)
 AND ((closed AND version<=cut.n) OR ($8 AND NOT closed))
ORDER BY bucket_start LIMIT LEAST($6,1000)+1;

-- Свои заявки: счёт ($1), период [$2,$3), верхняя версия ($4), последний order_id
-- ($5; NULL в начале), предел ($6), эпоха ($7), необязательная пара ($8).
-- Берётся последнее состояние каждой заявки внутри выбранного периода и среза.
WITH cut AS (SELECT * FROM exchange.watermark
 WHERE kind='model' AND source_epoch=$7 AND sequence>=$4)
SELECT DISTINCT ON((o.value->>'order_id')::uuid)
 o.value-'account_id' AS item,h.sequence
FROM exchange.history h CROSS JOIN LATERAL jsonb_array_elements(h.orders) o(value),cut
WHERE h.accounts@>ARRAY[$1::uuid] AND o.value->>'account_id'=$1::text
 AND h.committed_at>=$2 AND h.committed_at<$3 AND h.sequence<=$4
 AND ($5::uuid IS NULL OR (o.value->>'order_id')::uuid>$5)
 AND ($8::text IS NULL OR o.value->>'pair'=$8)
ORDER BY (o.value->>'order_id')::uuid,h.sequence DESC LIMIT LEAST($6,1000)+1;
-- export использует тот же запрос сделок/заявок и срез; CSV формирует сервис.
-- В этой транзакции выбирается один из вариантов QueryRecent, а не все подряд.
COMMIT;

-- 26b, 33b. QueryArchiveCatalog. Сначала проверяются верхняя версия ($1) и эпоха ($2).
-- Иная эпоха даёт 409, каталог ниже среза даёт 503, а не успешную пустую страницу.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SELECT c.sequence AS catalog_sequence,m.source_epoch,
 CASE WHEN m.source_epoch<>$2 OR c.source_epoch<>m.source_epoch THEN 'epoch_changed'
 WHEN c.sequence<$1 THEN 'behind' ELSE 'ok' END AS state
FROM exchange.watermark c CROSS JOIN exchange.watermark m
WHERE c.kind='catalog' AND m.kind='model';
-- Сам поиск: вид ($1), счёт из токена ($2; NULL публично), пара ($3; NULL разрешён
-- для my_orders/my_trades/export), интервал либо '' ($4), период [$5,$6),
-- курсор (first_sequence,page_id) ($7,$8), верхняя версия ($9), эпоха ($10).
SELECT c.* FROM exchange.archive_catalog c
 JOIN exchange.watermark w ON w.kind='catalog' AND w.source_epoch=$10 AND w.sequence>=$9
WHERE c.kind=$1 AND c.account_id IS NOT DISTINCT FROM $2::uuid
 AND ($3::text IS NULL OR c.pair=$3) AND c.candle_interval=$4
 AND c.from_time<$6 AND c.to_time>$5 AND c.first_sequence<=$9
 AND (c.first_sequence,c.page_id)>($7,$8)
ORDER BY c.first_sequence,c.page_id LIMIT 1;
COMMIT;
-- Страница закрепляет object_version, byte_offset, byte_length и sha256. Сервис
-- читает её из S3, фильтрует события <=as_of_sequence и продолжает курсор внутри файла.
-- Для сделок диапазоны построены по executed_at, для заявок по committed_at.

-- 15e. PutProjection. Один атомарный вызов на пакет из 1..1000 последовательных событий.
-- После ($1), JSON-массив ProjectionEvent ($2), готовые состояния свечей ($3), эпоха ($4).
-- Go проверяет схемы и диапазон, строит UTC-свечи детерминированно. S3 здесь не вызывается.
-- Сначала блокируется model; новые события начинаются ровно с sequence+1.
BEGIN;
SELECT sequence,source_epoch FROM exchange.watermark WHERE kind='model' FOR UPDATE;
PREPARE projection_range(bigint,jsonb,jsonb,bigint) AS
SELECT jsonb_array_length($2::jsonb) BETWEEN 1 AND 1000 AND NOT EXISTS(
 SELECT 1 FROM jsonb_array_elements($2::jsonb) WITH ORDINALITY x(value,n)
 WHERE (x.value->>'global_sequence')::bigint<>$1+x.n
 OR (x.value->>'fence_epoch')::bigint<>$4) AS valid_range;
-- Для новой записи: sequence=$1, эпоха=$4. Для полного повтора используется сверка:
-- номер перед пакетом ($1), массив событий ($2).
SELECT h.sequence FROM exchange.history h JOIN jsonb_array_elements($2::jsonb) x(value)
 ON h.sequence=(x.value->>'global_sequence')::bigint
WHERE h.sequence>$1 AND h.event_id=(x.value->>'event_id')::uuid
 AND h.payload_digest=digest(x.value::text,'sha256');
-- Если весь диапазон уже есть и хеши совпадают, вернуть прежний номер без записи.
-- Частичный диапазон, другой ID/хеш или эпоха: ROLLBACK, 409. Ниже только новый пакет.
PREPARE put_history(bigint,jsonb,jsonb,bigint) AS
WITH incoming AS (
 SELECT x.value e FROM jsonb_array_elements($2::jsonb) x(value)
), prepared AS (
 SELECT e,
 ARRAY(SELECT x.value->>'pair' FROM jsonb_array_elements(e->'orders') x(value)
  UNION SELECT x.value->>'pair' FROM jsonb_array_elements(e->'fills') x(value)) AS pairs,
 ARRAY(SELECT (x.value->>'account_id')::uuid FROM jsonb_array_elements(e->'balances') x(value)
  UNION SELECT (x.value->>'account_id')::uuid FROM jsonb_array_elements(e->'orders') x(value)
  UNION SELECT (x.value->>'maker_account_id')::uuid FROM jsonb_array_elements(e->'fills') x(value)
  UNION SELECT (x.value->>'taker_account_id')::uuid FROM jsonb_array_elements(e->'fills') x(value)) AS accounts,
 (SELECT tstzrange(min((f.value->>'executed_at')::timestamptz),
  max((f.value->>'executed_at')::timestamptz),'[]')
  FROM jsonb_array_elements(e->'fills') f(value) HAVING count(*)>0) AS span
 FROM incoming
)
INSERT INTO exchange.history
SELECT (e->>'event_id')::uuid,(e->>'global_sequence')::bigint,(e->>'committed_at')::timestamptz,
 pairs,accounts,e->'fills',e->'orders',(e->>'fence_epoch')::bigint,span,digest(e::text,'sha256')
FROM prepared;
PREPARE put_balances(bigint,jsonb,jsonb,bigint) AS
WITH changed AS (
 SELECT (e.value->>'global_sequence')::bigint n,(a.value->>'account_id')::uuid account_id,b.value b
 FROM jsonb_array_elements($2::jsonb) e(value)
 CROSS JOIN LATERAL jsonb_array_elements(e.value->'balances') a(value)
 CROSS JOIN LATERAL jsonb_array_elements(a.value->'balances') b(value)
), latest AS (
 SELECT DISTINCT ON(account_id,b->>'asset') * FROM changed ORDER BY account_id,b->>'asset',n DESC
)
INSERT INTO exchange.portfolio_balance
SELECT account_id,b->>'asset',(b->>'total')::numeric,(b->>'available')::numeric,
 (b->>'reserved_orders')::numeric,(b->>'reserved_withdrawals')::numeric,n FROM latest WHERE true
ON CONFLICT(account_id,asset) DO UPDATE SET total=EXCLUDED.total,available=EXCLUDED.available,
 reserved_orders=EXCLUDED.reserved_orders,reserved_withdrawals=EXCLUDED.reserved_withdrawals,
 sequence=EXCLUDED.sequence WHERE exchange.portfolio_balance.sequence<EXCLUDED.sequence;
PREPARE put_orders(bigint,jsonb,jsonb,bigint) AS
WITH changed AS (
 SELECT (e.value->>'global_sequence')::bigint n,o.value o
 FROM jsonb_array_elements($2::jsonb) e(value)
 CROSS JOIN LATERAL jsonb_array_elements(e.value->'orders') o(value)
), latest AS (
 SELECT DISTINCT ON(o->>'account_id',o->>'order_id') * FROM changed
 ORDER BY o->>'account_id',o->>'order_id',n DESC
)
INSERT INTO exchange.portfolio_order
SELECT (o->>'account_id')::uuid,(o->>'order_id')::uuid,o->>'status',o-'account_id',n FROM latest WHERE true
ON CONFLICT(account_id,order_id) DO UPDATE SET status=EXCLUDED.status,body=EXCLUDED.body,
 sequence=EXCLUDED.sequence WHERE exchange.portfolio_order.sequence<EXCLUDED.sequence;
-- Закрытые заявки уже сохранены в history, в текущем портфеле остаются только открытые.
DELETE FROM exchange.portfolio_order WHERE status NOT IN('new','partially_filled')
 AND sequence>$1 AND sequence<=$1+jsonb_array_length($2::jsonb);
PREPARE put_public_trades(bigint,jsonb,jsonb,bigint) AS
INSERT INTO exchange.public_trade
SELECT (f.value->>'trade_id')::uuid,f.value->>'pair',(f.value->>'price')::numeric,
 (f.value->>'quantity')::numeric,(f.value->>'executed_at')::timestamptz,
 (e.value->>'global_sequence')::bigint,$4
FROM jsonb_array_elements($2::jsonb) e(value)
CROSS JOIN LATERAL jsonb_array_elements(e.value->'fills') f(value);
-- В $3: готовые строки candles. Несколько изменений одной свечи объединены в Go.
-- Если изменилась закрытая свеча или данные той же версии, откатываем всю операцию.
PREPARE check_closed_candles(bigint,jsonb,jsonb,bigint) AS
SELECT c.pair,c.candle_interval,c.bucket_start FROM exchange.candles c
JOIN jsonb_to_recordset($3::jsonb) AS p(pair text,candle_interval text,bucket_start timestamptz,
 open numeric,high numeric,low numeric,close numeric,volume numeric,version bigint,closed boolean)
USING(pair,candle_interval,bucket_start)
WHERE (c.closed OR c.version=p.version)
 AND ROW(c.open,c.high,c.low,c.close,c.volume,c.closed)
 IS DISTINCT FROM ROW(p.open,p.high,p.low,p.close,p.volume,p.closed);
-- Этот SELECT обязан вернуть пустой набор.
PREPARE put_candles(bigint,jsonb,jsonb,bigint) AS
INSERT INTO exchange.candles
SELECT * FROM jsonb_to_recordset($3::jsonb) AS c(pair text,candle_interval text,
 bucket_start timestamptz,open numeric,high numeric,low numeric,close numeric,
 volume numeric,version bigint,closed boolean) WHERE true
ON CONFLICT(pair,candle_interval,bucket_start) DO UPDATE SET open=EXCLUDED.open,high=EXCLUDED.high,
 low=EXCLUDED.low,close=EXCLUDED.close,volume=EXCLUDED.volume,version=EXCLUDED.version,closed=EXCLUDED.closed
WHERE NOT exchange.candles.closed AND exchange.candles.version<EXCLUDED.version;
PREPARE advance_projection(bigint,jsonb,jsonb,bigint) AS
UPDATE exchange.watermark SET sequence=$1+jsonb_array_length($2::jsonb),source_epoch=$4
 WHERE kind='model' AND sequence=$1 AND source_epoch=$4 RETURNING sequence;
-- UPDATE обязан вернуть одну строку; иначе откатываются также история/остатки/свечи.
COMMIT;

-- 26c. RegisterArchivePage. Только после проверки успешного PUT объекта и его версии.
-- После ($1), до включительно ($2), JSON-описания страниц ($3), эпоха ($4), SHA-256 описи ($5).
-- В $3 от 1 до 5000 строк; sha256 записан шестнадцатеричной строкой. Go проверяет,
-- что границы каждой страницы входят в ($1,$2], а опись покрывает весь исходный диапазон.
-- Каталог может отставать от model, но не перескакивать незарегистрированный диапазон.
BEGIN;
SELECT sequence,source_epoch FROM exchange.watermark WHERE kind='catalog' FOR UPDATE;
SELECT pages_digest,through_sequence,source_epoch FROM exchange.archive_registration WHERE after_sequence=$1;
-- Прежняя запись с теми же $2/$4/$5 означает полный повтор без изменений.
-- Для нового пакета catalog.sequence=$1, эпоха=$4, model.sequence>=$2.
PREPARE register_pages(bigint,bigint,jsonb,bigint,bytea) AS
INSERT INTO exchange.archive_catalog
SELECT page_id,kind,account_id,pair,candle_interval,from_time,to_time,object_key,object_version,
 byte_offset,byte_length,decode(sha256,'hex'),first_sequence,last_sequence
FROM jsonb_to_recordset($3::jsonb) AS p(page_id text,kind text,account_id uuid,pair text,
 candle_interval text,from_time timestamptz,to_time timestamptz,object_key text,object_version text,
 byte_offset bigint,byte_length integer,sha256 text,first_sequence bigint,last_sequence bigint);
PREPARE register_range(bigint,bigint,jsonb,bigint,bytea) AS
INSERT INTO exchange.archive_registration VALUES($1,$2,$5,$4);
PREPARE advance_catalog(bigint,bigint,jsonb,bigint,bytea) AS
UPDATE exchange.watermark c SET sequence=$2
 FROM exchange.watermark m WHERE c.kind='catalog' AND c.sequence=$1 AND c.source_epoch=$4
 AND m.kind='model' AND m.source_epoch=$4 AND m.sequence>=$2 RETURNING c.sequence;
-- Нет одной обновлённой строки: ROLLBACK. Строки каталога и опись неизменны после COMMIT.
COMMIT;

-- 30. Публичная история в регионах. Полные history, balances и orders не публикуются.
-- Для фильтра удаления требуется прежняя строка каталога; account_id у переданных строк NULL.
ALTER TABLE exchange.archive_catalog REPLICA IDENTITY FULL;
CREATE PUBLICATION regional_public_history FOR TABLE
 exchange.public_trade(trade_id,pair,price,quantity,executed_at,sequence,source_epoch),
 exchange.candles(pair,candle_interval,bucket_start,open,high,low,close,volume,version,closed),
 exchange.archive_catalog(page_id,kind,account_id,pair,candle_interval,from_time,to_time,
  object_key,object_version,byte_offset,byte_length,sha256,first_sequence,last_sequence)
  WHERE (account_id IS NULL),
 exchange.watermark(kind,sequence,source_epoch);
-- Первичные ключи входят в списки колонок. Приёмник использует те же индексы для
-- доступных таблиц; роль публичного чтения не имеет таблиц личной истории.
GRANT USAGE ON SCHEMA exchange TO read_projector,read_api,public_history_reader;
GRANT SELECT,INSERT ON ALL TABLES IN SCHEMA exchange TO read_projector;
GRANT UPDATE ON exchange.watermark,exchange.portfolio_balance,exchange.portfolio_order,
 exchange.candles TO read_projector;
GRANT DELETE ON exchange.portfolio_order TO read_projector;
GRANT SELECT ON exchange.watermark,exchange.portfolio_balance,exchange.portfolio_order,
 exchange.history,exchange.public_trade,exchange.candles,exchange.archive_catalog TO read_api;
GRANT SELECT ON exchange.watermark,exchange.public_trade,exchange.candles TO public_history_reader;
-- 33b. Только на региональной копии, где каталог содержит исключительно открытые страницы.
GRANT SELECT ON exchange.archive_catalog TO public_history_reader;
-- READ восстанавливается из архива и подтверждённых событий, ещё не попавших в архив.
-- Физические резервные копии READ не делаются.
-- Очистку горячей истории выполняет администратор только после регистрации архива.
DELETE FROM exchange.history WHERE committed_at<now()-interval '30 days'
 AND COALESCE(upper(executed_span),committed_at)<now()-interval '30 days'
 AND sequence<=(SELECT sequence FROM exchange.watermark WHERE kind='catalog');
DELETE FROM exchange.public_trade WHERE executed_at<now()-interval '30 days'
 AND sequence<=(SELECT sequence FROM exchange.watermark WHERE kind='catalog');

-- IDENTITY. Данные клиентов из ЕС храним во Франкфурте.
-- Нет репликации этих таблиц в FIN, READ или региональную ленту.
CREATE SCHEMA exchange;
CREATE ROLE identity_worker NOLOGIN;
REVOKE ALL ON SCHEMA exchange FROM PUBLIC;
CREATE TABLE exchange.identity_account (
 account_id uuid PRIMARY KEY,home_region text NOT NULL,email_hmac bytea UNIQUE NOT NULL,
 email_ciphertext bytea NOT NULL,password_hash text NOT NULL,mfa_ciphertext bytea,
 pending_mfa_ciphertext bytea,document_ref text NOT NULL,
 country char(2) NOT NULL,kyc_status text NOT NULL,kyc_report_ref text,kyc_report jsonb,
 status text NOT NULL,policy_version bigint NOT NULL DEFAULT 1,version bigint NOT NULL DEFAULT 0,
 closed_at timestamptz,retain_until timestamptz,
 CHECK(closed_at IS NULL OR (retain_until IS NOT NULL AND retain_until>=closed_at+interval '5 years'))
);
CREATE TABLE exchange.identity_request (
 actor_scope text NOT NULL,operation text NOT NULL,key_hash bytea NOT NULL,
 request_digest bytea NOT NULL,encrypted_result bytea NOT NULL,
 PRIMARY KEY(actor_scope,operation,key_hash)
);
CREATE TABLE exchange.session (
 session_id uuid PRIMARY KEY,account_id uuid NOT NULL REFERENCES exchange.identity_account,
 refresh_hash bytea UNIQUE NOT NULL,generation bigint NOT NULL DEFAULT 0,
 expires_at timestamptz NOT NULL,revoked boolean NOT NULL DEFAULT false
);
CREATE INDEX session_account ON exchange.session(account_id);
CREATE TABLE exchange.api_key (
 key_id uuid PRIMARY KEY,account_id uuid NOT NULL REFERENCES exchange.identity_account,
 ed25519_public_key bytea NOT NULL CHECK(octet_length(ed25519_public_key)=32),
 scopes text[] NOT NULL,allowed_ips inet[] NOT NULL,revoked boolean NOT NULL DEFAULT false
);
CREATE INDEX api_key_account ON exchange.api_key(account_id);
CREATE TABLE exchange.assertion (
 assertion_id uuid PRIMARY KEY,account_id uuid NOT NULL REFERENCES exchange.identity_account,
 client_key_hash bytea NOT NULL,intent_digest bytea NOT NULL,signed_assertion bytea NOT NULL,
 issued_at timestamptz NOT NULL,expires_at timestamptz NOT NULL,
 CHECK(expires_at>issued_at AND expires_at<=issued_at+interval '30 seconds')
);

-- 17. IdentityStep. register/login/refresh/configureMfa/createApiKey/revokeApiKey/
-- authorizeWithdrawal и асинхронный результат KYC.
-- Изменение конкретного запроса и его encrypted_result фиксируются вместе.
-- До входа используем HMAC нормализованного email и сессию входа.
-- После входа проверяем account_id. Одного ключа для получения результата недостаточно.
-- При обновлении токена ключ остаётся привязан к исходной сессии.
-- Начало каждой операции: инициатор ($1), вид ($2), хеш ключа ($3).
BEGIN;
SELECT request_digest,encrypted_result FROM exchange.identity_request
 WHERE actor_scope=$1 AND operation=$2 AND key_hash=$3;
-- При найденном результате сервис повторно проверяет учётные данные, сравнивает digest
-- и возвращает прежний результат без изменения. Конкурентный запрос с тем же ключом
-- откатывается по PRIMARY KEY, затем читает уже записанное решение.
-- Найти аккаунт для проверки пароля: HMAC email ($1). Пароль и TOTP проверяет Go.
SELECT * FROM exchange.identity_account WHERE email_hmac=$1;
-- register: ID ($1), домашний регион ($2), HMAC/зашифрованный email ($3,$4),
-- хеш пароля ($5), страна ($6), региональная ссылка документа ($7).
INSERT INTO exchange.identity_account(account_id,home_region,email_hmac,email_ciphertext,
 password_hash,country,document_ref,kyc_status,status)
VALUES($1,$2,$3,$4,$5,$6,$7,'pending','mfa_pending') RETURNING *;
-- register/login без MFA выдают ТОЛЬКО bootstrap_token: aud=identity,
-- scope=mfa:enroll, срок <=300 с. Обычная сессия и торговые токены не создаются.
-- login с MFA: сессия ($1), аккаунт ($2), хеш refresh ($3), срок ($4).
INSERT INTO exchange.session(session_id,account_id,refresh_hash,expires_at)
SELECT $1,$2,$3,$4 FROM exchange.identity_account
 WHERE account_id=$2 AND mfa_ciphertext IS NOT NULL AND status NOT IN('blocked','closed') RETURNING *;
-- configureMfa.begin: аккаунт ($1), версия ($2), зашифрованный новый секрет ($3).
-- Для первой настройки нужен bootstrap. Для замены нужны identity:manage и действующий TOTP.
UPDATE exchange.identity_account SET pending_mfa_ciphertext=$3,version=version+1
 WHERE account_id=$1 AND version=$2 AND status NOT IN('blocked','closed') RETURNING *;
-- configureMfa.confirm: аккаунт ($1), версия после begin ($2). Сервис сверяет новый TOTP.
UPDATE exchange.identity_account SET mfa_ciphertext=pending_mfa_ciphertext,
 pending_mfa_ciphertext=NULL,status=CASE WHEN kyc_status='verified' THEN 'active' ELSE 'pending_kyc' END,
 policy_version=policy_version+1,version=version+1
WHERE account_id=$1 AND version=$2 AND pending_mfa_ciphertext IS NOT NULL
 AND status NOT IN('blocked','closed') RETURNING *;
-- createApiKey: key_id ($1), аккаунт ($2), открытый Ed25519 ($3), права ($4), CIDR ($5).
-- После проверки TOTP сервер сохраняет только открытый ключ; закрытый ключ не получает.
INSERT INTO exchange.api_key(key_id,account_id,ed25519_public_key,scopes,allowed_ips)
SELECT $1,$2,$3,$4,$5 FROM exchange.identity_account
WHERE account_id=$2 AND mfa_ciphertext IS NOT NULL AND kyc_status='verified' AND status='active'
 AND octet_length($3)=32 AND $4::text[]<@ARRAY['read','trade','withdraw']::text[]
 AND cardinality($4::text[]) BETWEEN 1 AND 3 AND cardinality($5::inet[]) BETWEEN 1 AND 20 RETURNING *;
-- revokeApiKey: ключ ($1), счёт из токена ($2), после проверки TOTP.
UPDATE exchange.api_key SET revoked=true WHERE key_id=$1 AND account_id=$2 RETURNING *;
-- Для выдачи разрешений проверяются все ключи владельца: аккаунт ($1).
SELECT key_id,ed25519_public_key,scopes,allowed_ips,revoked FROM exchange.api_key WHERE account_id=$1;
-- authorizeWithdrawal: assertion_id ($1), аккаунт ($2), хеш исходного ключа ($3),
-- хеш канонических реквизитов с memo ($4), подпись ($5), начало/конец ($6,$7).
-- Подпись связывает эти данные, policy_version и срок <=30 с; секрет TOTP не передаётся.
INSERT INTO exchange.assertion
SELECT $1,$2,$3,$4,$5,$6,$7 FROM exchange.identity_account
WHERE account_id=$2 AND mfa_ciphertext IS NOT NULL AND kyc_status='verified' AND status='active' RETURNING *;
-- Повтор берёт прежнее разрешение: ID ($1), владелец ($2).
SELECT signed_assertion,intent_digest,expires_at FROM exchange.assertion
 WHERE assertion_id=$1 AND account_id=$2;
-- Асинхронный KYC: аккаунт ($1), версия ($2), результат ($3), ссылка ($4), отчёт ($5), страна ($6).
UPDATE exchange.identity_account SET kyc_status=$3,kyc_report_ref=$4,kyc_report=$5,country=$6,
 status=CASE WHEN status IN('blocked','closed') THEN status
 WHEN $3='verified' AND mfa_ciphertext IS NOT NULL THEN 'active'
 WHEN mfa_ciphertext IS NULL THEN 'mfa_pending' ELSE 'pending_kyc' END,
 version=version+1,policy_version=policy_version+1 WHERE account_id=$1 AND version=$2 RETURNING *;
-- refresh сначала находит сессию по хешу ($1), затем проверяет аккаунт и поколение.
SELECT s.*,a.status,a.mfa_ciphertext,a.kyc_status,a.policy_version
 FROM exchange.session s JOIN exchange.identity_account a USING(account_id) WHERE s.refresh_hash=$1;
-- Обновление: session_id ($1), прежний хеш ($2), новый хеш ($3), поколение ($4).
UPDATE exchange.session s SET refresh_hash=$3,generation=s.generation+1
FROM exchange.identity_account a WHERE s.session_id=$1 AND s.account_id=a.account_id
 AND s.refresh_hash=$2 AND s.generation=$4 AND NOT s.revoked AND s.expires_at>now()
 AND a.status NOT IN('blocked','closed') AND a.mfa_ciphertext IS NOT NULL RETURNING s.*;
-- Для отзыва сессий: аккаунт ($1). Уже выданные короткие разрешения не продлеваются.
UPDATE exchange.session SET revoked=true WHERE account_id=$1 RETURNING session_id;
-- Закрытие: аккаунт ($1), версия ($2), время ($3). Пять лет отсчитываются от закрытия.
UPDATE exchange.identity_account SET status='closed',closed_at=$3,
 retain_until=$3+interval '5 years',version=version+1
 WHERE account_id=$1 AND version=$2 AND closed_at IS NULL RETURNING *;
-- В конце выбранной операции: инициатор ($1), операция ($2), хеш ключа ($3), digest ($4),
-- зашифрованный ответ ($5). INSERT и изменение выше входят в ОДНУ транзакцию.
INSERT INTO exchange.identity_request(actor_scope,operation,key_hash,request_digest,encrypted_result)
VALUES($1,$2,$3,$4,$5) RETURNING encrypted_result;
COMMIT;
-- Операция состоит только из нужной ветви, а не всех запросов подряд.
-- Ноль строк при ожидаемом UPDATE означает конфликт версии/прав: ROLLBACK.
-- После обрыва refresh сначала ищет identity_request, затем решает, нужно ли вращение;
-- повтор со старым refresh_token не создаёт вторую сессию или новое поколение.
-- Копии региональной БД и непрерывный WAL хранятся 35 дней в том же регионе.
GRANT USAGE ON SCHEMA exchange TO identity_worker;
GRANT SELECT,INSERT,UPDATE ON ALL TABLES IN SCHEMA exchange TO identity_worker;
