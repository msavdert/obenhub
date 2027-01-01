# Acme Corp: orders

Acme Corp is a fictional company; its people, customers and data are made up.
Its first system is an order database on the running slice 1 lab
([setup](../slice1/README.md)).

## What runs

- Database `orders_prod` on `pg-primary`, about 300,000 orders and
  1,000,000 order lines, with a change log in `ops.change_log`.
- Load: [`order-api.sh`](orders/order-api.sh) in a container of its own,
  `obenhub-acme-order-api` (slice 1's server image): `pgbench` through
  PgBouncer, 8 clients as role `app`, `application_name` `order_api`. On working
  days 5 to 30 transactions a second by hour (UTC), on Saturday and Sunday a
  third of that; 90 to 110 percent of it by the day, without randomness
  (`order-api.sh rate EPOCH` prints it).
- Stock sync: [inventory-sync 1.4](orders/changes/inventory-sync-1.4.sql),
  every minute, as role `inventory_sync` over the socket of `pg-primary`.

- Requests: the order API reports them as an instrumented service does, the
  metric `http.server.request.duration` of `service.name` `order-api` in
  slice 1's VictoriaMetrics
  ([requests](../../agent/README.md#requests)). This is a stand-in: there is no
  HTTP server, each request is a pgbench transaction, its routes are
  `POST /orders`, `GET /orders/{id}`, `GET /products/{id}` and
  `GET /reports/daily`. A request is counted when it ends and has no timeout: in
  the incident requests hang, and that shows as routes that stop. A transaction
  that pgbench drops as more than 2 s late is a 503 without a route (method
  `_OTHER`); these are counted only if the hang ends within the 300 s of the
  pgbench run that was active, otherwise its backlog is not logged.
- The database: Acme's Collector sends the metrics of `orders_prod`, its tables
  and its indexes, and the records of sequences that run out, as slice 1's
  Collector sends those of `app`, with the same resource attributes and the
  PostgreSQL pack's query files. The instance's own metrics stay with slice 1's
  Collector, and the heartbeat of the slow queries is not sent, because `down`
  would raise `PostgresSlowTierStalled`. Of the primary only: the standby has
  the same relations, replicated.
- Change records: Acme's Collector, `obenhub-acme-otelcol`
  ([configuration](orders/otelcol.yaml), the image of slice 1's Collector,
  which also makes the metric of pgbench's log), reads `ops.change_log` every 30 s as `otel_monitor` and sends the changes of
  the last 48 hours (at most 100) and a heartbeat to slice 1's VictoriaLogs, where the diagnosis event finds it
  ([change records](../../agent/README.md#change-records)). The records stay
  there after `down`, as long as VictoriaLogs keeps logs.

## Use

```sh
mise run lab:up                        # slice 1
mise run lab:acme:up                   # create, seed and start the load
lab/acme/orders/acme.sh status
lab/acme/orders/acme.sh incident-start # apply inventory-sync 2.0
lab/acme/orders/acme.sh incident-stop  # end the incident; roll back to 1.4
lab/acme/orders/acme.sh incident-forget # remove the change records of the incidents
mise run lab:acme:down                 # remove database, role and processes
```

`load-stop` and `load-start` pause and resume the load and the stock sync, in
the version that the change log names. After a restart of `pg-primary` run
`load-start`: the restart ends the stock sync, the load goes on. A restart of
the machine ends both.

[inventory-sync 2.0](orders/changes/inventory-sync-2.0.sql) writes all stock
rows in one transaction and waits for the supplier before committing. The
supplier here never answers: the session stays idle in its transaction, order
placements wait for its row locks and the PgBouncer pool fills. This lasts
until `incident-stop` (at most a week).

## Variants of the incident

`incident-start VARIANT` gives the same symptom, orders waiting for row locks
on the stock rows, with other change records or another cause:

| variant | change records | what holds the rows |
|---|---|---|
| `full` (default) | inventory-sync 2.0, described | inventory-sync 2.0 |
| `terse` | inventory-sync 2.0, "Version 2.0." | inventory-sync 2.0 |
| `decoy` | order-api 3.7.1 about stock row locks; three minutes later the record of `terse` | inventory-sync 2.0 |
| `innocent` | inventory-sync 1.5, a new log format | three minutes later, a person's [stock count](orders/stock-count.sql) in `psql` (role `postgres`) that is never committed |

1.5 has no script of its own: the job goes on running the statements of 1.4.
`INCIDENT_GAP` (seconds) changes the three minutes. `incident-stop` ends every
variant, also a session that is not one of these and has been idle in a
transaction for 10 seconds; only the 2.0 variants get a rollback record.

`incident-forget` makes `ops.change_log` anew with its first row only, and
refuses while an incident runs. The copies in VictoriaLogs stay.

## Not beside a lab run

`lab:down` also removes Acme's two containers, which are on the lab's network
and not part of its Compose project.

`up` refuses while the lab suite lock is held, and a slice 1 scenario refuses
to start while `orders_prod` exists. Run `lab:acme:down` first. The exception
is a planned incident (`PLANNED_RESULTS`, `lab/scenarios/lib-core.sh`): one
scenario beside the load, for an agent to investigate, with its record outside
`runs.jsonl`.
