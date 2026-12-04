-- PostgreSQL. Таблицы, ключи и запросы криптобиржи.
-- Номера соответствуют схеме и таблице контрактов в отчёте.
-- В запросах $1, $2 и т. д. обозначают параметры одного обращения к БД.


-- Торговый журнал и снимки

CREATE TABLE exchange.writer (
 singleton boolean PRIMARY KEY DEFAULT true CHECK(singleton),
 epoch bigint NOT NULL CHECK(epoch>0), owner_id uuid NOT NULL,
 last_sequence bigint NOT NULL DEFAULT 0,
 active_region text NOT NULL DEFAULT 'tokyo', replica_region text DEFAULT 'singapore',
  replica_application text NOT NULL DEFAULT 'singapore_financial',
  replica_user text NOT NULL DEFAULT 'replication_sg',
  replica_epoch bigint, replica_system_id text,
 replica_addr inet, replica_cert_dn text
);
CREATE TABLE exchange.journal (
 global_sequence bigint PRIMARY KEY,
 event_id uuid NOT NULL UNIQUE,
 fence_epoch bigint NOT NULL,
 committed_at timestamptz NOT NULL,
 actor_account_id uuid NOT NULL,
 operation text NOT NULL,
 idempotency_key_hash bytea NOT NULL CHECK(octet_length(idempotency_key_hash)=32),
 request_digest bytea NOT NULL CHECK(octet_length(request_digest)=32),
 client_order_id text,
 record jsonb NOT NULL,
 feed_payload jsonb NOT NULL,
 inserted_xid xid8 NOT NULL DEFAULT pg_current_xact_id(),
 UNIQUE(actor_account_id,operation,idempotency_key_hash)
);
CREATE UNIQUE INDEX journal_client_order ON exchange.journal(actor_account_id,client_order_id)
 WHERE record->>'command_kind'='place' AND client_order_id IS NOT NULL;
CREATE INDEX journal_time ON exchange.journal(committed_at,global_sequence);
CREATE TABLE exchange.batches (
 batch_id uuid PRIMARY KEY,digest bytea NOT NULL,epoch bigint NOT NULL,
 first_sequence bigint NOT NULL,last_sequence bigint NOT NULL
);
CREATE TABLE exchange.consumer_cursor(
 consumer_id text PRIMARY KEY,sequence bigint NOT NULL DEFAULT 0,
 source_epoch bigint NOT NULL DEFAULT 0,updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE exchange.checkpoint (
 checkpoint_id uuid NOT NULL,kind text NOT NULL CHECK(kind IN('financial','feed')),
 sequence bigint NOT NULL,part_no integer NOT NULL,total_parts integer NOT NULL,
 sha256 bytea NOT NULL,payload bytea NOT NULL,complete boolean NOT NULL DEFAULT false,
 PRIMARY KEY(checkpoint_id,part_no)
);
CREATE TABLE exchange.checkpoint_manifest (
 checkpoint_id uuid PRIMARY KEY,kind text NOT NULL,sequence bigint NOT NULL,
 total_parts integer NOT NULL,published_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE exchange.public_seed(
 checkpoint_id uuid NOT NULL,part_no integer NOT NULL,total_parts integer NOT NULL,
 sequence bigint NOT NULL,sha256 bytea NOT NULL,payload bytea NOT NULL,
 complete boolean NOT NULL DEFAULT false,PRIMARY KEY(checkpoint_id,part_no)
);
CREATE TABLE exchange.public_seed_manifest(
 checkpoint_id uuid PRIMARY KEY,sequence bigint NOT NULL,total_parts integer NOT NULL,
 published_at timestamptz NOT NULL
);

-- 3a. AppendBatch. Записать команды, результат и изменения счетов.
-- Одна транзакция проверяет право ведущего и ожидаемый номер журнала.
-- Сохраняются запись финансового журнала, очищенное событие для рассылки и ключ повтора.
-- При повторе того же запроса с прежним ключом БД возвращает сохранённый результат. Журнал допускает только добавление.
-- Вызов принимает номер пакета ($1), хеш его содержимого ($2), идентификатор ведущего ($3),
-- его текущую эпоху ($4), ожидаемый последний номер журнала ($5) и массив команд ($6).
SELECT * FROM exchange.append_batch($1, $2, $3, $4, $5, $6);
-- Прежний результат ищется по счёту ($1), виду операции ($2) и хешу клиентского ключа ($3).
SELECT request_digest,record->'result' AS result,global_sequence
FROM exchange.journal WHERE actor_account_id=$1 AND operation=$2 AND idempotency_key_hash=$3;

-- 3b. WaitReplica. Разрешить отправку подписанного вывода.
-- После записи ядро проверяет событие по номеру и event_id. Другая региональная копия
-- должна подтвердить сохранение журнала на диске. При переключении исходная запись
-- может остаться в прежней эпохе. Право ведущего, регион и подтверждение проверяются заново.
-- При отсутствии подтверждения вывод ждёт.
-- Передаются номер записи с подписанным выводом ($1), текущая эпоха ведущего ($2),
-- идентификатор этого события ($3) и идентификатор действующего ведущего ($4).
SELECT * FROM exchange.wait_replica($1, $2, $3, $4);

-- 3c, 4a. ReadJournal. Прочитать события после сохранённого номера.
-- Резерв ядра читает финансовую запись. Сервис рассылки получает только очищенные события.
-- Резерв передаёт свой идентификатор ($1), номер, после которого читает ($2),
-- последний применённый номер ($3), последний сохранённый в архиве номер ($4)
-- и максимальное число новых записей ($5).
SELECT * FROM exchange.warm_journal($1, $2, $3, $4, $5);
-- Рассылка передаёт номер, после которого читает ($1), и максимальное число записей ($2).
SELECT * FROM exchange.feed_journal($1, $2);

-- 3d, 4b. ReadCheckpoint. Прочитать опубликованный снимок.
-- Ядро запрашивает часть финансового снимка. Сервис рассылки запрашивает публичный снимок стакана.
-- Для первого запроса задаются вид снимка ($1) и номер его части ($2).
SELECT p.checkpoint_id,p.kind,p.sequence,p.part_no,p.total_parts,p.sha256,p.payload,true AS complete
FROM exchange.checkpoint p JOIN exchange.checkpoint_manifest m USING(checkpoint_id)
WHERE p.checkpoint_id=(SELECT checkpoint_id FROM exchange.checkpoint_manifest
 WHERE kind=$1 ORDER BY sequence DESC LIMIT 1) AND p.part_no=$2;
-- Для публичного снимка передаётся только номер части ($1).
SELECT * FROM exchange.feed_checkpoint($1);

-- 3e, 3f. SaveCheckpoint. Сохранить часть снимка.
-- Каждая часть имеет номер и контрольную сумму. Финансовый снимок становится доступным
-- после записи всех частей и отдельной отметки готовности. Публичный снимок состоит из одной части.
-- Передаются идентификатор снимка ($1), его вид ($2), номер учтённой записи журнала ($3),
-- номер части ($4), общее число частей ($5), контрольная сумма ($6) и байты части ($7).
SELECT * FROM exchange.save_checkpoint($1, $2, $3, $4, $5, $6, $7);

-- 3g. AcknowledgeWarmCursor. Подтвердить позицию резерва.
-- Номер обработанной записи может только увеличиваться. При очистке журнала
-- учитываются подтверждённые позиции всех обязательных читателей.
-- Резерв передаёт текущую эпоху ($1), последний применённый номер ($2)
-- и позицию журнала, сохранённую на его диске ($3).
SELECT * FROM exchange.acknowledge_warm_cursor($1, $2, $3);

-- Портфель, сделки, свечи и архивный каталог

CREATE TABLE exchange.history (
 event_id uuid PRIMARY KEY,sequence bigint NOT NULL UNIQUE,committed_at timestamptz NOT NULL,
 pairs text[] NOT NULL,accounts uuid[] NOT NULL,fills jsonb NOT NULL,orders jsonb NOT NULL,
 public_fills jsonb NOT NULL,source_epoch bigint NOT NULL,executed_span tstzrange
);
CREATE INDEX history_time ON exchange.history(committed_at,sequence);
CREATE INDEX history_execution_span ON exchange.history USING gist(executed_span) WHERE executed_span IS NOT NULL;
CREATE INDEX history_pairs ON exchange.history USING gin(pairs);
CREATE INDEX history_accounts ON exchange.history USING gin(accounts);
CREATE TABLE exchange.candles (
 pair text NOT NULL,candle_interval text NOT NULL
  CHECK(candle_interval IN('1m','5m','15m','1h','4h','1d','1w','1M')),
 bucket_start timestamptz NOT NULL,
 open numeric NOT NULL,high numeric NOT NULL,low numeric NOT NULL,close numeric NOT NULL,
 volume numeric NOT NULL CHECK(volume>=0),version bigint NOT NULL,closed boolean NOT NULL,
 PRIMARY KEY(pair,candle_interval,bucket_start),
 CHECK(low<=open AND low<=close AND high>=open AND high>=close AND low<=high)
);
CREATE TABLE exchange.archive_catalog (
 page_id text PRIMARY KEY,kind text NOT NULL,account_id uuid,pair text NOT NULL,
 candle_interval text NOT NULL DEFAULT '',from_time timestamptz NOT NULL,to_time timestamptz NOT NULL,
 object_key text NOT NULL,object_version text NOT NULL,byte_offset bigint NOT NULL,
 byte_length integer NOT NULL CHECK(byte_length BETWEEN 1 AND 200000),sha256 bytea NOT NULL,
 first_sequence bigint NOT NULL,last_sequence bigint NOT NULL
);
CREATE INDEX catalog_lookup ON exchange.archive_catalog(kind,account_id,pair,candle_interval,from_time,first_sequence);
CREATE TABLE exchange.archive_registration(
 after_sequence bigint PRIMARY KEY,through_sequence bigint NOT NULL UNIQUE,
 pages_digest bytea NOT NULL CHECK(octet_length(pages_digest)=32),source_epoch bigint NOT NULL);
CREATE TABLE exchange.watermark(kind text PRIMARY KEY,sequence bigint NOT NULL DEFAULT 0,
 source_epoch bigint NOT NULL DEFAULT 0);
CREATE TABLE exchange.portfolio_balance(
 account_id uuid NOT NULL,asset text NOT NULL,total numeric NOT NULL,
 available numeric NOT NULL CHECK(available>=0),reserved_orders numeric NOT NULL CHECK(reserved_orders>=0),
 reserved_withdrawals numeric NOT NULL CHECK(reserved_withdrawals>=0),sequence bigint NOT NULL,
 PRIMARY KEY(account_id,asset),CHECK(total=available+reserved_orders+reserved_withdrawals)
);
CREATE TABLE exchange.portfolio_order(
 account_id uuid NOT NULL,order_id uuid NOT NULL,status text NOT NULL,body jsonb NOT NULL,
 sequence bigint NOT NULL,PRIMARY KEY(account_id,order_id)
);
CREATE INDEX portfolio_open ON exchange.portfolio_order(account_id,order_id)
 WHERE status IN('new','partially_filled');

-- 15a. QueryPortfolio. Вернуть остатки и открытые заявки.
-- Остатки, открытые заявки, номер операции и эпоха читаются одним снимком БД.
-- Если нужная версия не появилась за 200 мс, сервис отвечает 503.
-- Если эпоха в метке не совпадает с текущей, сервис отвечает 409.
-- Клиент задаёт счёт ($1), минимальную версию ($2), идентификатор последней заявки предыдущей страницы ($3),
-- число заявок на странице ($4) и ожидаемую эпоху истории ($5).
SELECT * FROM exchange.query_portfolio($1, $2, $3, $4, $5);

-- 15b. QueryRecent. Прочитать сделки, свечи или свои заявки.
-- Для сделки используется индекс по диапазону времени исполнения, затем проверяется время самой сделки.
-- Первая страница закрепляет эпоху и верхний номер операции. Для продолжения БД проверяет оба.
-- После смены истории клиент получает 409 и начинает с первой страницы. Публичная выдача скрывает счета и комиссии.
-- Для сделок задаются пара ($1), счёт для личной истории ($2), начало и конец периода ($3, $4),
-- номер операции ($5) и идентификатор сделки ($6), на которых закончилась предыдущая страница,
-- размер страницы ($7), закреплённый верхний номер ($8) и эпоха ($9). Для публичной истории счёт равен NULL.
WITH cut AS MATERIALIZED(SELECT g.* FROM exchange.watermark w
 CROSS JOIN LATERAL exchange.history_cut(w.sequence,w.source_epoch,$8,$9)g WHERE w.kind='model'),
candidates AS MATERIALIZED(SELECT h.sequence,h.fills FROM exchange.history h,cut
 WHERE h.executed_span IS NOT NULL AND h.executed_span && tstzrange($3,$4,'[)') AND h.sequence>= $5 AND h.sequence<=cut.sequence
 AND ($1 IS NULL OR h.pairs@>ARRAY[$1]) AND ($2 IS NULL OR h.accounts@>ARRAY[$2])),
page AS(SELECT h.sequence,CASE WHEN $2 IS NULL
 THEN exchange.public_fills(jsonb_build_array(f.value))->0 ELSE f.value END AS value
 FROM candidates h CROSS JOIN LATERAL jsonb_array_elements(h.fills)f(value)
 WHERE ($1 IS NULL OR f.value->>'pair'=$1)
 AND (f.value->>'executed_at')::timestamptz >=$3 AND (f.value->>'executed_at')::timestamptz<$4
 AND ($2 IS NULL OR f.value->>'maker_account_id'=$2::text OR f.value->>'taker_account_id'=$2::text)
 AND (h.sequence,f.value->>'trade_id')>($5,$6)
 ORDER BY h.sequence,f.value->>'trade_id' LIMIT LEAST($7,1000))
SELECT jsonb_build_object('as_of_sequence',cut.sequence::text,'source_epoch',cut.source_epoch::text,
 'rows',COALESCE((SELECT jsonb_agg(to_jsonb(page) ORDER BY page.sequence,page.value->>'trade_id') FROM page),'[]')) FROM cut;

-- Для свечей передаются пара ($1), интервал ($2), начало и конец периода ($3, $4),
-- время начала последней свечи предыдущей страницы ($5), размер страницы ($6),
-- закреплённый верхний номер ($7), признак включения текущей свечи ($8) и эпоха ($9).
WITH cut AS MATERIALIZED(SELECT CASE WHEN $8 THEN w.sequence ELSE g.sequence END sequence,g.source_epoch
 FROM exchange.watermark w CROSS JOIN LATERAL exchange.history_cut(w.sequence,w.source_epoch,$7,$9)g
 WHERE w.kind='model'),
page AS(SELECT c.* FROM exchange.candles c,cut WHERE pair=$1 AND candle_interval=$2
 AND bucket_start>=$3 AND bucket_start<$4 AND bucket_start>$5
 AND ((closed AND version<=cut.sequence) OR ($8 AND NOT closed))
 ORDER BY bucket_start LIMIT LEAST($6,1000))
SELECT jsonb_build_object('as_of_sequence',cut.sequence::text,'source_epoch',cut.source_epoch::text,
 'rows',COALESCE((SELECT jsonb_agg(to_jsonb(page) ORDER BY page.bucket_start) FROM page),'[]')) FROM cut;

-- Для своих заявок передаются счёт ($1), начало и конец периода ($2, $3),
-- верхний номер среза ($4), идентификатор последней заявки предыдущей страницы ($5), размер страницы ($6) и эпоха ($7).
WITH cut AS MATERIALIZED(SELECT g.* FROM exchange.watermark w
 CROSS JOIN LATERAL exchange.history_cut(w.sequence,w.source_epoch,$4,$7)g WHERE w.kind='model'),
page AS(SELECT DISTINCT ON((o.value->>'order_id')::uuid) o.value,h.sequence
 FROM exchange.history h CROSS JOIN LATERAL jsonb_array_elements(h.orders)o(value),cut
 WHERE h.accounts@>ARRAY[$1] AND o.value->>'account_id'=$1::text
 AND h.committed_at>=$2 AND h.committed_at<$3 AND h.sequence<=cut.sequence
 AND (o.value->>'order_id')::uuid>$5
 ORDER BY (o.value->>'order_id')::uuid,h.sequence DESC LIMIT LEAST($6,1000))
SELECT jsonb_build_object('as_of_sequence',cut.sequence::text,'source_epoch',cut.source_epoch::text,
 'rows',COALESCE((SELECT jsonb_agg(to_jsonb(page) ORDER BY page.value->>'order_id') FROM page),'[]')) FROM cut;

-- 15c. QueryArchiveCatalog. Найти страницу старой истории.
-- Ответ содержит версию объекта, смещение, длину и контрольную сумму. Метка проверяется
-- в том же снимке БД. Уже выбранный объект можно дочитать по закреплённой версии.
-- Передаются вид истории ($1), счёт ($2), пара ($3), интервал свечи либо пустая строка ($4),
-- начало и конец периода ($5, $6), исходный номер ($7) и идентификатор страницы ($8) из предыдущего ответа,
-- верхний номер среза ($9) и ожидаемая эпоха ($10). Для публичной страницы счёт равен NULL.
WITH cut AS MATERIALIZED(SELECT g.* FROM exchange.watermark c
 JOIN exchange.watermark m ON m.kind='model'
 CROSS JOIN LATERAL exchange.history_cut(c.sequence,m.source_epoch,$9,$10,c.source_epoch)g
 WHERE c.kind='catalog'),
page AS(SELECT c.* FROM exchange.archive_catalog c,cut
 WHERE kind=$1 AND account_id IS NOT DISTINCT FROM $2
 AND ($3 IS NULL OR pair=$3) AND candle_interval=$4 AND from_time<$6 AND to_time>$5
 AND first_sequence<=cut.sequence AND (first_sequence,page_id)>($7,$8)
 ORDER BY first_sequence,page_id LIMIT 1)
SELECT jsonb_build_object('as_of_sequence',cut.sequence::text,'source_epoch',cut.source_epoch::text,
 'page',(SELECT to_jsonb(page) FROM page)) FROM cut;

-- 15d. ReadProjectionEvents. Прочитать изменения портфеля.
-- Источник возвращает очищенные изменения остатков, заявок и сделок. В позицию подтверждения
-- попадает меньший из двух сохранённых номеров: портфеля и архивного каталога.
-- Сервис передаёт номер, после которого читает ($1), меньший из двух сохранённых номеров ($2)
-- и максимальное число новых событий ($3).
SELECT * FROM exchange.read_projection_events($1, $2, $3);

-- 15e. PutProjection. Сохранить изменения и номер последнего события.
-- Портфель, история и номер применённого события меняются вместе. Повтор того же пакета безопасен.
-- Передаются номер перед началом пакета ($1) и массив изменений ($2).
SELECT * FROM exchange.put_projection($1, $2);

-- 15f. RegisterArchivePage. Добавить проверенные страницы в каталог.
-- В одном обращении передаются опись, границы событий и эпоха. Запись публикуется после
-- проверки версии и контрольной суммы объекта. Нельзя продвинуть каталог через пропуск в истории.
-- Передаются номер перед пакетом ($1), последний исходный номер пакета ($2),
-- описания проверенных страниц ($3) и ожидаемая эпоха истории ($4).
SELECT * FROM exchange.register_archive_page($1, $2, $3, $4);

-- Для регионального чтения распространяются только публичные сделки, свечи и строки каталога.
-- Счета, личные заявки, адреса вывода и подписи в региональную выдачу не попадают.
-- Публичная копия использует те же индексы для доступных ей полей.

-- Кошелёк

CREATE TABLE wallet.address(account_id uuid,network text,address text NOT NULL,
 address_id uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(),
 PRIMARY KEY(account_id,network),UNIQUE(network,address));
CREATE TABLE wallet.transfer (
 transfer_id uuid PRIMARY KEY,account_id uuid NOT NULL,network text NOT NULL,asset text NOT NULL,
 kind text NOT NULL CHECK(kind IN('deposit','withdrawal')),client_key_hash bytea NOT NULL,
 request_digest bytea NOT NULL,amount numeric(78,18) NOT NULL CHECK(amount>0),fee numeric(78,18) NOT NULL DEFAULT 0 CHECK(fee>=0),
 destination_ciphertext bytea NOT NULL,state text NOT NULL,version bigint NOT NULL DEFAULT 0,
 lease_owner uuid,lease_epoch bigint NOT NULL DEFAULT 0,lease_until timestamptz,
 unsigned_payload bytea,signed_bytes bytea,tx_hash text,output_index integer,core_sequence bigint,
 CHECK(kind='withdrawal' OR (tx_hash IS NOT NULL AND output_index>=0)),
 UNIQUE(account_id,kind,client_key_hash),UNIQUE(network,tx_hash,output_index)
);
CREATE INDEX wallet_work ON wallet.transfer(state,lease_until);
CREATE UNIQUE INDEX wallet_withdrawal_tx ON wallet.transfer(network,tx_hash)
 WHERE kind='withdrawal' AND tx_hash IS NOT NULL;
CREATE TABLE wallet.request_result(
 account_id uuid NOT NULL,operation text NOT NULL,key_hash bytea NOT NULL,
 request_digest bytea NOT NULL,result jsonb NOT NULL,
 PRIMARY KEY(account_id,operation,key_hash));
CREATE TABLE wallet.deposit(network text,tx_hash text,output_index integer,transfer_id uuid UNIQUE NOT NULL,
 PRIMARY KEY(network,tx_hash,output_index));
CREATE TABLE wallet.nonce(network text,signer text,nonce numeric(78,0),transfer_id uuid UNIQUE NOT NULL,
 PRIMARY KEY(network,signer,nonce));
CREATE TABLE wallet.utxo(network text,tx_hash text,output_index integer,transfer_id uuid NOT NULL,
 PRIMARY KEY(network,tx_hash,output_index));

-- 16. WalletStep. Получить адрес, принять перевод или сохранить следующий этап.
-- Запрос адреса возвращает прежний адрес счёта в выбранной сети. Пополнение определяется
-- сетью, хешем транзакции и номером выхода. Два выхода могут зачислиться разным клиентам.
-- При повторе того же выхода БД возвращает прежний перевод. Статус доступен его владельцу.
SELECT * FROM wallet.address WHERE account_id=$1 AND network=$2;
INSERT INTO wallet.address(account_id,network,address) VALUES($1,$2,$3)
 ON CONFLICT(account_id,network) DO UPDATE SET address=wallet.address.address RETURNING *;
-- При зачислении передаются номер перевода ($1), счёт ($2), сеть ($3), валюта ($4),
-- хеш транзакции ($5), номер выхода ($6), сумма ($7), хеш реквизитов операции ($8)
-- и зашифрованный адрес получателя ($9).
SELECT * FROM wallet.observe_deposit($1, $2, $3, $4, $5, $6, $7, $8, $9);
SELECT * FROM wallet.transfer WHERE account_id=$1 AND transfer_id=$2;

-- 16. Подготовка и подпись вывода.
-- По первичному ключу transfer_id кошелёк читает реквизиты и статус вывода.
SELECT network, asset, amount, fee, destination_ciphertext, state, unsigned_payload, signed_bytes, tx_hash
FROM wallet.transfer WHERE transfer_id = $1 AND kind = 'withdrawal';

-- До подписи кошелёк сохраняет исходные байты в unsigned_payload. В той же транзакции
-- он закрепляет за переводом порядковый номер операции в wallet.nonce или выбранные выходы в wallet.utxo.
-- Первичные ключи этих таблиц не дают использовать тот же номер или выход для другого перевода.
-- После подписи в wallet.transfer записываются подписанные байты (signed_bytes), хеш (tx_hash)
-- и статус 'signed'. При повторе кошелёк читает уже сохранённые байты.
-- Ключ (account_id, kind, client_key_hash) не даёт создать второй вывод по тому же запросу.
-- Уникальный индекс wallet_withdrawal_tx связывает хеш транзакции в данной сети с одним выводом.

-- Региональная база учётных записей

CREATE TABLE exchange.identity_account (
 account_id uuid PRIMARY KEY,home_region text NOT NULL,email_hmac bytea UNIQUE NOT NULL,
 email_ciphertext bytea NOT NULL,password_hash text NOT NULL,mfa_ciphertext bytea,
 pending_mfa_ciphertext bytea,
 country char(2) NOT NULL,kyc_status text NOT NULL,kyc_report_ref text,kyc_report jsonb,
 status text NOT NULL,policy_version bigint NOT NULL DEFAULT 1,version bigint NOT NULL DEFAULT 0,
 closed_at timestamptz,retain_until timestamptz,
 CHECK(closed_at IS NULL OR (retain_until IS NOT NULL AND retain_until>=closed_at+interval '5 years'))
);
CREATE TABLE exchange.identity_request (
 actor_scope text NOT NULL,operation text NOT NULL,key_hash bytea NOT NULL,request_digest bytea NOT NULL,
 encrypted_result bytea NOT NULL,PRIMARY KEY(actor_scope,operation,key_hash)
);
CREATE TABLE exchange.session(session_id uuid PRIMARY KEY,account_id uuid NOT NULL REFERENCES exchange.identity_account,
 refresh_hash bytea UNIQUE NOT NULL,generation bigint NOT NULL DEFAULT 0,expires_at timestamptz NOT NULL,revoked boolean NOT NULL DEFAULT false);
CREATE TABLE exchange.api_key(key_id uuid PRIMARY KEY,account_id uuid NOT NULL REFERENCES exchange.identity_account,
 ed25519_public_key bytea NOT NULL,scopes text[] NOT NULL,allowed_ips inet[] NOT NULL,revoked boolean NOT NULL DEFAULT false);
CREATE TABLE exchange.assertion(assertion_id uuid PRIMARY KEY,account_id uuid NOT NULL,intent_digest bytea NOT NULL,
 signed_assertion bytea NOT NULL,issued_at timestamptz NOT NULL,expires_at timestamptz NOT NULL,
 CHECK(expires_at>issued_at AND expires_at<=issued_at+interval '30 seconds'));

-- 17. IdentityStep. Регистрация, вход, ключи и второй фактор.
-- Сохранённый результат ищется по ключу запроса и выдаётся после проверки учётных данных.
-- Если с тем же ключом пришёл запрос с другими данными, сервис отвечает 409.
-- Изменение и результат запроса сохраняются в одной транзакции.
-- Для второго фактора используется одноразовый код из приложения-аутентификатора.
-- При первой настройке сервис проверяет код, после чего подключает этот способ подтверждения.
-- Разрешение на вывод связывается с реквизитами.
-- Хеши паролей, документы и ссылки на отчёт остаются в домашнем регионе клиента.
-- Найти прежнее решение.
SELECT request_digest,encrypted_result
 FROM exchange.identity_request WHERE actor_scope=$1 AND operation=$2 AND key_hash=$3;

-- Найти учётную запись.
SELECT * FROM exchange.identity_account WHERE email_hmac=$1;

-- Зарегистрировать клиента.
INSERT INTO exchange.identity_account(account_id,home_region,email_hmac,email_ciphertext,
 password_hash,country,kyc_status,status)
 VALUES($1,$2,$3,$4,$5,$6,'pending','mfa_pending') RETURNING *;

-- Открыть сессию.
INSERT INTO exchange.session(session_id,account_id,refresh_hash,expires_at)
 VALUES($1,$2,$3,$4) RETURNING *;

-- Начать настройку приложения-аутентификатора.
UPDATE exchange.identity_account SET pending_mfa_ciphertext=$3,version=version+1
 WHERE account_id=$1 AND version=$2 AND status<>'closed' RETURNING *;

-- Подтвердить настройку одноразовым кодом.
UPDATE exchange.identity_account SET mfa_ciphertext=pending_mfa_ciphertext,
 pending_mfa_ciphertext=NULL,status=CASE WHEN kyc_status='verified' THEN 'active' ELSE 'pending_kyc' END,
 policy_version=policy_version+1,version=version+1
 WHERE account_id=$1 AND version=$2 AND pending_mfa_ciphertext IS NOT NULL RETURNING *;

-- Создать ключ.
INSERT INTO exchange.api_key(key_id,account_id,ed25519_public_key,scopes,allowed_ips)
 SELECT $1,$2,$3,$4,$5 FROM exchange.identity_account
 WHERE account_id=$2 AND mfa_ciphertext IS NOT NULL AND kyc_status='verified' AND status='active'
 AND octet_length($3)=32 AND $4<@ARRAY['read','trade','withdraw']::text[]
 AND cardinality($4)>0 AND cardinality($5) BETWEEN 1 AND 20 RETURNING *;

-- Отозвать ключ.
UPDATE exchange.api_key SET revoked=true WHERE key_id=$1 AND account_id=$2 RETURNING *;

-- Сохранить подтверждение операции.
INSERT INTO exchange.assertion VALUES($1,$2,$3,$4,$5,$6) RETURNING *;

-- Записать результат проверки документов.
UPDATE exchange.identity_account SET kyc_status=$3,kyc_report_ref=$4,kyc_report=$5,country=$6,
 status=CASE WHEN $3='verified' AND mfa_ciphertext IS NOT NULL THEN 'active'
             WHEN mfa_ciphertext IS NULL THEN 'mfa_pending' ELSE 'pending_kyc' END,
 version=version+1,policy_version=policy_version+1
 WHERE account_id=$1 AND version=$2 RETURNING *;

-- Обновить сессию.
UPDATE exchange.session SET refresh_hash=$3,generation=generation+1 WHERE session_id=$1
 AND refresh_hash=$2 AND generation=$4 AND NOT revoked AND expires_at>now() RETURNING *;

-- Закрыть учётную запись.
UPDATE exchange.identity_account SET status='closed',closed_at=$3,
 retain_until=$3+interval '5 years',version=version+1
 WHERE account_id=$1 AND version=$2 AND closed_at IS NULL RETURNING *;
-- Для сохранения результата передаются инициатор запроса ($1), вид операции ($2),
-- хеш клиентского ключа ($3), хеш содержимого запроса ($4) и результат ($5).
SELECT * FROM exchange.save_identity_result($1, $2, $3, $4, $5);
