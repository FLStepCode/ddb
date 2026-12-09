# Стенд BD_KLT в WSL2

| Сервис Compose | Порт на localhost | Роль |
|---|---:|---|
| `hq` | 55432 | Заказы, брони, оплаты и консолидированные остатки, доставки и самовывозы |
| `region-moscow` | 55433 | Остатки, доставки, самовывозы и исполнение заказов Московской области |
| `region-novosibirsk` | 55434 | Остатки, доставки, самовывозы и исполнение заказов Новосибирской области |
| `setup-order-execution` | — | Установка триггеров и подписок HQ на региональные данные и события исполнения |

На всех трёх узлах используется PostgreSQL 17 и база `bd_klt`. Таблицы `orders` и `reservations` существуют только на HQ. Регион получает свой фрагмент `order_execution_state` с регионом, подтверждённым статусом заказа и признаком ожидающих складских операций `stock_pending`. Также регион получает свои оплаты. Справочники и каталог приходят через `hq_common`.

Каждый регион ведёт свои `stock_balances`, `deliveries` и `pickups`. HQ объединяет данные двух регионов в одноимённых таблицах для чтения. Регион для доставки или самовывоза определяется по заказу. Регион существующего заказа фиксирован. При изменении доставки или самовывоза регион проверяет подтверждённый статус заказа, а при начале выдачи также проверяет `stock_pending`.

| Направление | Что передаётся |
|---|---|
| HQ → регион склада | `stock_reservation_commands` с адресом региона места хранения и идентификатором `event_id` |
| HQ → регион заказа | `order_execution_state`, `payments`, запросы отмены `order_cancellation_commands` |
| Регион → HQ | `stock_balances`, `stock_reservation_results`, `deliveries`, `pickups`, `order_cancellation_results` в одной подписке на регион |
| Регион исполнения → HQ | `order_execution_outbox` в отдельной подписке на события исполнения |

На HQ новая бронь имеет статус `REQUESTED`. Регион атомарно проверяет наличие, изменяет складской остаток и записывает результат. HQ сопоставляет результат с командой по `event_id` и переводит бронь в `RESERVED` или `REJECTED`. Списание и освобождение также подтверждаются регионом. Пока команда выполняется, HQ сохраняет последний подтверждённый статус и показывает ожидающую операцию по отсутствию обработанного ответа на `event_id`.

Запись в `REQUESTED` исключается из расчёта стоимости. HQ блокирует перевод в `PAID` и `FULFILLED`, пока есть незавершённые складские операции. Регион использует реплицируемый `stock_pending` при начале доставки и выдаче самовывоза. Если выдача опередила новую складскую команду, HQ запросит списание и для поздно подтверждённой брони. Если заказ отменён во время ожидания и позднее регион подтвердит резерв, HQ автоматически отправит команду на его освобождение. Отказ по первоначальному запросу остаётся в `REJECTED` с причиной. При отказе подтверждённой операции её результат записывается с причиной и статус брони сохраняется.

Подписки `stock_from_moscow` и `stock_from_novosibirsk` используют `origin = any` по умолчанию. Поэтому HQ получает изменения, сделанные региональным триггером во время применения команды из HQ, вместе с ответом. Чтобы отменить заказ, HQ отправляет команду в регион заказа и сохраняет текущий статус до ответа. Пока ответ ожидается, HQ блокирует другие переходы и новые брони. Регион подтверждает отмену только до начала доставки или фактического самовывоза.

## 1. Запуск

В Ubuntu 22.04 под WSL2 проверь доступность Docker.

```bash
docker info
docker compose version
```

Распакуй архив в файловую систему Ubuntu и перейди в его каталог.

```bash
unzip /path/to/BD_KLT_T2_Replication_triggers.zip
cd BD_KLT_T2_Replication
```

Если прежний стенд занимает те же порты, останови его в его каталоге. Для запуска текущей схемы из каталога с `compose.yaml` выполни команды ниже.

```bash
docker compose up -d
docker compose ps -a
```

Для первой установки этой версии нужны пустые тома с новой схемой региональной доставки, самовывоза и отмены. Скрипты инициализации PostgreSQL выполняются при создании пустых томов. Если тома содержат данные предыдущей версии, сначала сохрани их. Для замены схемы на таких томах нужен отдельный перенос данных и перенастройка существующих подписок. Повторный запуск на томах уже инициализированной новой версии сохраняет данные.

Подключи функцию `bd_sql` один раз в текущей сессии Bash из каталога проекта. Она выполняет SQL в базе `bd_klt` на выбранном узле.

```bash
source ./bd_sql.sh
```

Дождись состояния `Exited (0)` у `setup-order-execution`. Для диагностики запуска и подписок выполни команды ниже.

```bash
docker compose logs --tail=80 hq region-moscow region-novosibirsk setup-order-execution
bd_sql region-moscow -c "SELECT srsubstate, count(*) FROM pg_subscription_rel GROUP BY srsubstate;"
bd_sql region-novosibirsk -c "SELECT srsubstate, count(*) FROM pg_subscription_rel GROUP BY srsubstate;"
```

В каждом регионе ожидается `r | 22`. Из них 18 таблиц относятся к `hq_common`, четыре к региональной публикации. HQ получает события из `order_execution_events`, а остатки, доставки, самовывозы и ответы из `regional_stock` обоих регионов.

### Одиночные проверки репликации

Проверь публикации, слоты источников и подписки на всех узлах.

```bash
bd_sql hq -c "SELECT pubname, count(*) FROM pg_publication_tables GROUP BY pubname ORDER BY pubname;"
bd_sql hq -c "SELECT slot_name, plugin, active, confirmed_flush_lsn FROM pg_replication_slots ORDER BY slot_name;"
bd_sql region-moscow -c "SELECT pubname, tablename FROM pg_publication_tables;"
bd_sql region-moscow -c "SELECT slot_name, plugin, active FROM pg_replication_slots ORDER BY slot_name;"
bd_sql region-novosibirsk -c "SELECT pubname, tablename FROM pg_publication_tables;"
bd_sql region-novosibirsk -c "SELECT slot_name, plugin, active FROM pg_replication_slots ORDER BY slot_name;"

subscription_state="
  SELECT s.subname, s.subenabled, r.srsubstate, count(*) AS tables
  FROM pg_subscription AS s
  LEFT JOIN pg_subscription_rel AS r ON r.srsubid = s.oid
  GROUP BY s.subname, s.subenabled, r.srsubstate ORDER BY s.subname, r.srsubstate;"
bd_sql hq -c "$subscription_state"
bd_sql region-moscow -c "$subscription_state"
bd_sql region-novosibirsk -c "$subscription_state"
```

| Узел | Публикации | Постоянные слоты `pgoutput` с `active = t` | Включённые подписки после синхронизации |
|---|---|---|---|
| HQ | `hq_common` — 18 таблиц, `hq_moscow` и `hq_novosibirsk` — по 4 | `bd_klt_moscow`, `bd_klt_novosibirsk` | `order_execution_moscow` и `order_execution_novosibirsk` по 1 таблице в `r`, `stock_from_moscow` и `stock_from_novosibirsk` по 5 таблиц в `r` |
| Москва | `order_execution_events` и `regional_stock` | `order_execution_moscow`, `stock_from_moscow` | `sub_moscow`, 22 таблицы в `r` |
| Новосибирск | `order_execution_events` и `regional_stock` | `order_execution_novosibirsk`, `stock_from_novosibirsk` | `sub_novosibirsk`, 22 таблицы в `r` |

Проверь ошибки применения и начального копирования. На свежем исправном стенде оба счётчика равны нулю.

```bash
subscription_errors='SELECT subname, apply_error_count, sync_error_count FROM pg_stat_subscription_stats ORDER BY subname;'
bd_sql hq -c "$subscription_errors"
bd_sql region-moscow -c "$subscription_errors"
bd_sql region-novosibirsk -c "$subscription_errors"
```

При повторяющейся ошибке `pg_..._sync_... does not exist` найди таблицы, которые ещё синхронизируются. На исправном стенде запросы возвращают 0 строк. Если таблица остаётся в `f` и ошибка по её слоту повторяется, сохрани журнал HQ и соответствующего подписчика. Состояние `f` означает, что исходные строки скопированы и таблица ещё не готова к обычному применению изменений.

```bash
pending="SELECT srrelid::regclass AS table_name, srsubstate FROM pg_subscription_rel WHERE srsubstate <> 'r' ORDER BY 1;"
bd_sql hq -c "$pending"
bd_sql region-moscow -c "$pending"
bd_sql region-novosibirsk -c "$pending"
docker compose logs --tail=80 hq region-moscow region-novosibirsk setup-order-execution
```

Проверь размещение таблиц и справочник доставок. На HQ ожидается `orders | reservations`, в обоих регионах — два `NULL`. Справочник содержит `CANCELLED`, `DONE`, `NEW`, `PROGRESS`.

```bash
tables="SELECT to_regclass('public.orders') AS orders, to_regclass('public.reservations') AS reservations;"
bd_sql hq -P 'null=NULL' -c "$tables"
bd_sql region-moscow -P 'null=NULL' -c "$tables"
bd_sql region-novosibirsk -P 'null=NULL' -c "$tables"
bd_sql region-moscow -c "SELECT code FROM delivery_statuses ORDER BY code;"
bd_sql region-novosibirsk -c "SELECT code FROM delivery_statuses ORDER BY code;"
```

### Консолидация и изменение количества товара

HQ подписывается на оба региональных набора остатков и объединяет их в `stock_balances`. На исходных данных ожидается 30 строк для 10 мест хранения на HQ и по 15 строк для 5 мест в каждом регионе.

```bash
stock_counts='SELECT count(*) AS balances, count(DISTINCT location_id) AS locations FROM stock_balances;'
bd_sql hq -c "$stock_counts"
bd_sql region-moscow -c "$stock_counts"
bd_sql region-novosibirsk -c "$stock_counts"

stock_snapshot='SELECT region_address_id, location_id, product_id, on_hand, reserved FROM stock_balances;'
diff -u \
  <(bd_sql hq -At -c "$stock_snapshot" | LC_ALL=C sort) \
  <({ bd_sql region-moscow -At -c "$stock_snapshot"; bd_sql region-novosibirsk -At -c "$stock_snapshot"; } | LC_ALL=C sort)
```

Пустой вывод `diff` означает, что объединение региональных строк совпадает с HQ по ключам и значениям, включая количество и резерв. После изменения данных дождись применения подписки и повтори сравнение.

Отдельно проверь изменение физического количества. На исходных данных для выбранной пары ожидается `21 | 0`. Увеличь `on_hand` на три единицы в Москве. Дождись `24 | 0` в HQ, а запрос в Новосибирске должен вернуть 0 строк. После проверки верни исходное количество.

```bash
stock_key="location_id = '00000006-0000-4000-8000-000000000001' AND product_id = '00000003-0000-4000-8000-000000000001'"
stock_read="SELECT on_hand, reserved FROM stock_balances WHERE $stock_key;"
bd_sql hq -c "$stock_read"
bd_sql region-moscow -c "UPDATE stock_balances SET on_hand = on_hand + 3 WHERE $stock_key;"
bd_sql hq -c "$stock_read"
bd_sql region-moscow -c "$stock_read"
bd_sql region-novosibirsk -c "$stock_read"
```

```bash
bd_sql region-moscow -c "UPDATE stock_balances SET on_hand = on_hand - 3 WHERE $stock_key;"
bd_sql hq -c "$stock_read"
```

Проверка общей публикации на примере цены ноутбука. После увеличения цены на HQ оба региона должны показать 50 000 вместо 49 990. После сверки верни исходную цену. Выполняй проверку при отсутствии параллельных изменений этой цены.

```bash
offer_key="offer_id = '0000000a-0000-4000-8000-000000000001'"
offer_read="SELECT current_price FROM regional_offers WHERE $offer_key;"
bd_sql hq -c "UPDATE regional_offers SET current_price = current_price + 10 WHERE $offer_key;"
bd_sql region-moscow -c "$offer_read"
bd_sql region-novosibirsk -c "$offer_read"
```

```bash
bd_sql hq -c "UPDATE regional_offers SET current_price = current_price - 10 WHERE $offer_key;"
bd_sql region-moscow -c "$offer_read"
bd_sql region-novosibirsk -c "$offer_read"
```

## 2. Заказ, бронь и оплата на HQ

Сценарий рассчитан на свежий стенд. Создай заказ для Московской области и забронируй два монитора по 12 500 каждый.

```bash
bd_sql hq <<'SQL'
INSERT INTO orders (order_id, region_address_id, customer_id, created_at)
VALUES ('00000008-0000-4000-8000-000000000101',
        '00000005-0000-4000-8000-000000000004',
        '00000007-0000-4000-8000-000000000001', now());

INSERT INTO reservations (reservation_id, line_no, order_id, location_id, product_id, quantity)
VALUES ('00000009-0000-4000-8000-000000000101', 1,
        '00000008-0000-4000-8000-000000000101',
        '00000006-0000-4000-8000-000000000001',
        '00000003-0000-4000-8000-000000000002', 2);

SQL
```

Дождись `RESERVED` на HQ. Для выбранной пары `location_id, product_id` в Московской области и на HQ будет `16 | 2`.

```bash
bd_sql hq -c "
  SELECT s.name, c.operation, r.applied_at, r.rejection_reason
  FROM reservations AS b JOIN reservation_statuses AS s USING (reservation_status_id)
  JOIN stock_reservation_commands AS c USING (reservation_id, line_no)
  LEFT JOIN stock_reservation_results AS r USING (event_id)
  WHERE b.reservation_id = '00000009-0000-4000-8000-000000000101';"
```

При переходе заказа в `PAID` HQ считает стоимость по броням `RESERVED` и `PICKED` по формуле `SUM(quantity * current_price)`. Цена берётся из `regional_offers` для региона заказа. Сумма оплат включает только строки с заполненным `paid_at`. При отсутствии цены хотя бы для одного товара или недостаточной оплате переход отклоняется.

Проверь, что попытка выставить статус до оплаты завершается ошибкой с требуемой суммой 25 000.

```bash
bd_sql hq -c "
  UPDATE orders SET status_id = (SELECT status_id FROM order_statuses WHERE name = 'PAID')
  WHERE order_id = '00000008-0000-4000-8000-000000000101';"
```

Зарегистрируй две оплаты и повтори переход.

```bash
bd_sql hq <<'SQL'
INSERT INTO payments (payment_id, order_id, amount, paid_at)
VALUES (gen_random_uuid(), '00000008-0000-4000-8000-000000000101', 10000, now()),
       (gen_random_uuid(), '00000008-0000-4000-8000-000000000101', 15000, now());

UPDATE orders SET status_id = (SELECT status_id FROM order_statuses WHERE name = 'PAID')
WHERE order_id = '00000008-0000-4000-8000-000000000101';
SQL
```

## 3. Исполнение в регионе

Дождись статуса `PAID` в Московской области. В Новосибирской области этот заказ отсутствует.

```bash
bd_sql region-moscow -c "
  SELECT s.name FROM order_execution_state e JOIN order_statuses s USING (status_id)
  WHERE e.order_id = '00000008-0000-4000-8000-000000000101';"
```

Создай доставку и локальную запись исполнения в Москве. Затем запроси переход в `READY`.

```bash
bd_sql region-moscow <<'SQL'
INSERT INTO deliveries (order_id, destination_address_id)
VALUES ('00000008-0000-4000-8000-000000000101', '00000005-0000-4000-8000-000000000012');

INSERT INTO order_execution (order_id, status_id)
SELECT order_id, status_id FROM order_execution_state
WHERE order_id = '00000008-0000-4000-8000-000000000101';

UPDATE order_execution SET status_id = (SELECT status_id FROM order_statuses WHERE name = 'READY')
WHERE order_id = '00000008-0000-4000-8000-000000000101';
SQL
```

Запрос попадает в региональный `order_execution_outbox`. HQ применяет подтверждённый переход, записывает его в `order_status_history` и публикует новый статус в `order_execution_state`. Регион обновляет локальный статус исполнения при получении подтверждения. Если HQ отклоняет запрос по правилам оплаты, проверки исполнения или отмены, причина остаётся в `order_execution_inbox.rejection_reason`.

В Москве запусти доставку и отметь её завершение. Когда изменение в `PROGRESS` придёт в HQ, он отправит на склад команды на списание. После подтверждения активные брони переходят в `PICKED`, а остаток этой пары становится `14 | 0`.

```bash
bd_sql region-moscow <<'SQL'
UPDATE deliveries SET delivery_status = 'PROGRESS'
WHERE order_id = '00000008-0000-4000-8000-000000000101';

UPDATE deliveries SET delivery_status = 'DONE'
WHERE order_id = '00000008-0000-4000-8000-000000000101';
SQL
```

Дождись `PICKED` и `DONE` на HQ, а также подтверждённого `READY` в `order_execution` региона. Для брони используй запрос из раздела 2. Проверь консолидацию доставки и запроси завершение.

```bash
bd_sql hq -c "
  SELECT delivery_status FROM deliveries WHERE order_id = '00000008-0000-4000-8000-000000000101';"
bd_sql region-moscow -c "
  UPDATE order_execution SET status_id = (SELECT status_id FROM order_statuses WHERE name = 'FULFILLED')
  WHERE order_id = '00000008-0000-4000-8000-000000000101';"
```

HQ проверяет по консолидированным таблицам, что доставка в `DONE` или у самовывоза заполнен `pickup_at`. Для `FULFILLED` также нужны закрытые брони и отсутствие незавершённых складских операций. Подтверждённое регионом время самовывоза запускает такое же списание, как начало доставки.

Запросы ниже проверяют маршрут конкретного события после выполнения этого сценария. В регионе и на HQ ожидаются три ревизии для тестового заказа. Первая регистрирует исполнение в `PAID`, вторая запрашивает `READY`, третья — `FULFILLED`. У всех записей inbox должно быть время обработки, а в истории HQ ожидаются только два применённых перехода.

```bash
bd_sql region-moscow -c "
  SELECT revision, s.name, occurred_at
  FROM order_execution_outbox AS e JOIN order_statuses AS s USING (status_id)
  WHERE e.order_id = '00000008-0000-4000-8000-000000000101' ORDER BY revision;"
bd_sql hq -c "
  SELECT revision, s.name, processed_at, rejection_reason
  FROM order_execution_inbox AS e JOIN order_statuses AS s USING (status_id)
  WHERE e.order_id = '00000008-0000-4000-8000-000000000101' ORDER BY revision;"
bd_sql hq -c "
  SELECT s.name, changed_at
  FROM order_status_history AS h JOIN order_statuses AS s USING (status_id)
  WHERE h.order_id = '00000008-0000-4000-8000-000000000101' ORDER BY changed_at;"
```

### Запрос отмены и ответ региона

Подставь UUID тестового заказа. HQ записывает запрос в `order_cancellation_commands`. Повторный запрос использует уже ожидающую команду. Если регион подтвердит отмену, он выставит доставке `CANCELLED`, если доставка была в `NEW`. Затем HQ выставит заказу `CANCELLED` и отправит команды на освобождение броней.

```bash
cancel_order_id='<UUID заказа>'
bd_sql hq -c "
  UPDATE orders SET status_id = (SELECT status_id FROM order_statuses WHERE name = 'CANCELLED')
  WHERE order_id = '$cancel_order_id';"
bd_sql hq -c "
  SELECT s.name AS order_status, c.event_id,
         CASE WHEN r.event_id IS NULL THEN 'pending'
              WHEN r.rejection_reason IS NULL THEN 'accepted'
              ELSE 'rejected' END AS cancellation,
         r.rejection_reason
  FROM orders AS o JOIN order_statuses AS s USING (status_id)
  JOIN order_cancellation_commands AS c USING (order_id)
  LEFT JOIN order_cancellation_results AS r USING (event_id)
  WHERE o.order_id = '$cancel_order_id' ORDER BY c.requested_at DESC;"
```

Повтори запрос чтения после репликации. Регион откажет при прохождении доставки через `PROGRESS` или `DONE`, либо при заполненном `pickup_at`. HQ сохранит прежний статус заказа и полученную причину отказа. Для отмены, запрошенной через региональную `order_execution`, причина отказа также появится в `order_execution_inbox`.

## 4. Одиночные проверки правил и сквозные сценарии

### Запрос брони без сохранения тестовых данных

Обе брони создаются в `REQUESTED`, а команды видны только внутри этой транзакции. Остаток на HQ остаётся `21 | 0` на свежем стенде. После `ROLLBACK` регион не получит ни одной команды. Сохранение и подтверждение реальных броней проверяют сценарии ниже.

```bash
bd_sql hq <<'SQL'
BEGIN;

INSERT INTO orders (order_id, region_address_id, customer_id, created_at)
VALUES ('00000008-0000-4000-8000-000000000102',
        '00000005-0000-4000-8000-000000000004',
        '00000007-0000-4000-8000-000000000001', now());

INSERT INTO reservations (reservation_id, line_no, order_id, location_id, product_id, quantity)
VALUES ('00000009-0000-4000-8000-000000000102', 1, '00000008-0000-4000-8000-000000000102',
        '00000006-0000-4000-8000-000000000001', '00000003-0000-4000-8000-000000000001', 2),
       ('00000009-0000-4000-8000-000000000103', 2, '00000008-0000-4000-8000-000000000102',
        '00000006-0000-4000-8000-000000000001', '00000003-0000-4000-8000-000000000001', 1);
SELECT b.line_no, s.name, c.operation
FROM reservations AS b JOIN reservation_statuses AS s USING (reservation_status_id)
JOIN stock_reservation_commands AS c USING (reservation_id, line_no)
WHERE b.order_id = '00000008-0000-4000-8000-000000000102' ORDER BY b.line_no;

SELECT on_hand, reserved FROM stock_balances
WHERE location_id = '00000006-0000-4000-8000-000000000001'
  AND product_id = '00000003-0000-4000-8000-000000000001';

ROLLBACK;
SQL
```

### Сохранение записей о заказах

`DELETE` и `TRUNCATE` блокируются для `orders`, `reservations`, `deliveries`, `pickups`, `payments`, `order_execution_state`, `order_execution`, `order_execution_inbox`, `order_execution_outbox`, `order_status_history`, `stock_reservation_commands`, `stock_reservation_results`, `order_cancellation_commands` и `order_cancellation_results` на узлах, где эти таблицы существуют. Освобождай бронь переводом в `RELEASED` или отменой заказа. Журналы событий и история сохраняются.

Региональная подписка по-прежнему может убрать строку из локальной копии, если после обновления на HQ она больше не попадает под фильтр региона.

### Запуск сценариев

Запускай проверки по имени из корня проекта. Каждый сценарий создаёт собственные заказы, поэтому его можно выполнить отдельно. Полные шаги и ожидаемые результаты приведены в [описании сценариев](scenarios/README.md).

| Что проверить | Команда | Ожидаемый результат |
|---|---|---|
| Начальное состояние и списание при доставке | `bash scenarios/positive.sh delivery` | `NEW` для заказа, `REQUESTED → RESERVED` для брони, затем `PICKED` и списание двух единиц один раз |
| Начальное состояние и выдачу при самовывозе | `bash scenarios/positive.sh pickup` | `pickup_at = NULL` при создании, затем `PICKED` и списание одной единицы |
| Дополнительную бронь и освобождение резерва | `bash scenarios/positive.sh cancel` | Две отдельные брони переходят в `RELEASED`, итоговое количество и резерв совпадают с исходными |
| Бронь сверх наличия | `bash scenarios/negative.sh overbooking` | Регион отклоняет команду, HQ фиксирует `REJECTED`, остатки сохраняются |
| Недоплату и отсутствие региональной цены | `bash scenarios/negative.sh payment` | Статус заказа остаётся `NEW` |
| Запрещённые переходы заказа | `bash scenarios/negative.sh transitions` | Регион отклоняет ранний переход, HQ отклоняет смену конечного статуса и новую бронь закрытого заказа |
| Условия `FULFILLED` | `bash scenarios/negative.sh fulfillment` | Открытая бронь, незавершённая доставка и незаполненный `pickup_at` блокируют завершение |
| Условия отмены и самовывоза | `bash scenarios/negative.sh cancellation` | Начавшаяся доставка и состоявшийся самовывоз блокируют отмену, выдать отменённый заказ нельзя |
| Региональную запись и консолидацию способов получения | `bash scenarios/negative.sh ownership` | HQ видит оба региона. Запись через HQ или другой регион отклоняется |
| Взаимоисключение способов получения | `bash scenarios/negative.sh exclusive_method` | Добавление второго способа отклоняется |
| Неизменность состава брони и её конечных статусов | `bash scenarios/negative.sh reservation_fields` | Нельзя поменять количество, товар, место хранения или вернуть завершённую бронь в `RESERVED` |
| Бронь в `REQUESTED` | `bash scenarios/negative.sh pending` | Оплата и завершение блокируются до ответа |
| Конкурентный запрос всего свободного остатка | `bash scenarios/negative.sh concurrent_reservations` | Одна бронь подтверждена, вторая отклонена |
| Запрет удаления записей заказов | `bash scenarios/negative.sh deletion` | `DELETE` и `TRUNCATE` отклоняются на HQ и в обоих регионах |

Все проверки одной группы запускаются командой без аргументов `bash scenarios/positive.sh` или `bash scenarios/negative.sh`. Выполняй группы последовательно на учебном стенде. Позитивные сценарии оставляют тестовые заказы и списывают выданный товар.

## 5. Остановка

```bash
docker compose stop
```

Для чтения данных региона используй роль `bd_reader`. Команды сценария выполняются учебной ролью `bd_admin`.

## Т‑3. Редактор покупателей

Запустите стенд по разделу 1. В каталоге репозитория один раз создайте роль на HQ и задайте ей пароль в интерактивном запросе psql.

```bash
docker compose exec -T hq psql -v ON_ERROR_STOP=1 -U bd_admin -d bd_klt < app/customer_editor.sql
docker compose exec hq psql -U bd_admin -d bd_klt -c '\password customer_editor'
python3 -m venv .venv
source .venv/bin/activate
pip install -r app/requirements.txt
export DATABASE_URL='postgresql://customer_editor@127.0.0.1:55432/bd_klt'
read -rs -p 'Пароль customer_editor: ' PGPASSWORD
export PGPASSWORD
uvicorn app.main:app --host 127.0.0.1 --port 8000
```

Откройте http://127.0.0.1:8000 в браузере. [Модель, эскизы экранов и контрольные примеры](app/design.md).

### Удалённый стенд Т‑3

| Машина | Адрес в сети стенда | Назначение |
|---|---|---|
| db-timur-1 | 10.110.3.35 | HQ, PostgreSQL и сервис `bd-klt-editor` |
| db-timur-2 | 10.110.3.126 | Московский регион |
| db-timur-3 | 10.110.3.110 | Новосибирский регион |

Чтобы открыть редактор, запустите туннель и оставьте терминал открытым:

```bash
ssh -N -o ExitOnForwardFailure=yes -L 127.0.0.1:18000:127.0.0.1:8000 debian@10.210.3.32
```

Перейдите по адресу http://127.0.0.1:18000. Сервис работает на HQ под системной учётной записью `customer_editor` и подключается к локальной базе через Unix-сокет. PostgreSQL передаёт изменения между машинами по внутренней сети.

Для проверки служб и подписки московского узла:

```bash
ssh debian@10.210.3.32 'systemctl is-active bd-klt-editor postgresql@17-main'
ssh -J debian@10.210.3.32 debian@10.110.3.126 \
  "sudo -u postgres psql -d bd_klt -c 'SELECT subname, pid, latest_end_time FROM pg_stat_subscription'"
```
