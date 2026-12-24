# Acme Corp: orders

Acme Corp is a fictional company; its people, customers and data are made up.
Its first system is an order database on the running slice 1 lab
([setup](../slice1/README.md)).

## What runs

- Database `orders_prod` on `pg-primary`, about 300,000 orders and
  1,000,000 order lines, with a change log in `ops.change_log`.
- Load: `pgbench` (in the `pg-primary` container) through PgBouncer, 8 clients
  as role `app`, `application_name` `order_api`, 5 to 30 transactions a second
  by hour (UTC).
- Stock sync: [inventory-sync 1.4](orders/changes/inventory-sync-1.4.sql),
  every minute, as role `inventory_sync` over the socket of `pg-primary`.

- Change records: a Collector of its own, `obenhub-acme-otelcol`
  ([configuration](orders/otelcol.yaml), the image of slice 1's Collector),
  reads `ops.change_log` every 30 s as `otel_monitor` and sends the changes of
  the last 48 hours (at most 100) and a heartbeat to slice 1's VictoriaLogs, where the diagnosis event finds it
  ([change records](../../agent/README.md#change-records)). The records stay
  there after `down`, as long as VictoriaLogs keeps logs.

## Use

```sh
mise run lab:up                        # slice 1
mise run lab:acme:up                   # create, seed and start the load
lab/acme/orders/acme.sh status
lab/acme/orders/acme.sh incident-start # apply inventory-sync 2.0
lab/acme/orders/acme.sh incident-stop  # roll back to 1.4
mise run lab:acme:down                 # remove database, role and processes
```

`load-stop` and `load-start` pause and resume the load and the stock sync, in
the version that the change log names. After a restart of `pg-primary` run
`load-start`: the restart ends both.

[inventory-sync 2.0](orders/changes/inventory-sync-2.0.sql) writes all stock
rows in one transaction and waits for the supplier before committing. The
supplier here never answers: the session stays idle in its transaction, order
placements wait for its row locks and the PgBouncer pool fills. This lasts
until `incident-stop` (at most a week).

## Not beside a lab run

`lab:down` also removes the change Collector, which is on the lab's network and
not part of its Compose project.

`up` refuses while the lab suite lock is held, and a slice 1 scenario refuses
to start while `orders_prod` exists. Run `lab:acme:down` first.
