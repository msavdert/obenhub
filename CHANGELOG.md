# Changelog

## [0.33.0](https://github.com/msavdert/obenhub/compare/v0.32.0...v0.33.0) (2027-01-02)


### ⚠ BREAKING CHANGES

* **packs:** the cnpg pack renames CloudNativePG's log fields to the jsonlog names (sql_state_code is now state_code, user_name is user, database_name is dbname; the table is in packs/cnpg/README.md) and drops `message`, which is the record's body. Own queries on the old names need the change; records stored before it keep the old names, and the packs' rules no longer match those.

### Features

* **acme:** the database orders_prod is collected per table, index and sequence ([#532](https://github.com/msavdert/obenhub/issues/532)) ([1372e2d](https://github.com/msavdert/obenhub/commit/1372e2dbc93ddf16c6d75938449267e267699dc8))
* **agent:** change records carry the previous version ([#450](https://github.com/msavdert/obenhub/issues/450)) ([af81c6d](https://github.com/msavdert/obenhub/commit/af81c6d0238583d99865afbe283353de2449b61e))
* **agent:** DDL statements are change records of the diagnosis event ([#460](https://github.com/msavdert/obenhub/issues/460)) ([677b2d5](https://github.com/msavdert/obenhub/commit/677b2d596ebe975db9b7c9ec41257d66f46193a3))
* **agent:** diagnosis events of the alerts delivered on slice1 ([#453](https://github.com/msavdert/obenhub/issues/453)) ([658ec48](https://github.com/msavdert/obenhub/commit/658ec488e931c3fb052da226f318473b10ccf442))
* **agent:** name the WAL writers in the event of PostgresWalSpike ([#462](https://github.com/msavdert/obenhub/issues/462)) ([0883bfd](https://github.com/msavdert/obenhub/commit/0883bfd627c120f1de2dfb9b2a4c42e1d0149437))
* **agent:** pgBackRest's own log in the event, and where a blocking session comes from ([#529](https://github.com/msavdert/obenhub/issues/529)) ([757a076](https://github.com/msavdert/obenhub/commit/757a076a1e6eaa8c99a8d7daa116fcfc77bffcd9))
* **agent:** the diagnosis event compares the request rate with the same time yesterday and a week ago ([#526](https://github.com/msavdert/obenhub/issues/526)) ([20fcaa1](https://github.com/msavdert/obenhub/commit/20fcaa134791ff346951620045220adb04713edd))
* **agent:** the diagnosis event names the blocking sessions of an Oracle database ([#522](https://github.com/msavdert/obenhub/issues/522)) ([9a0e98e](https://github.com/msavdert/obenhub/commit/9a0e98e66412bb543307cf5c3941cae5c8549d11))
* **agent:** the diagnosis event says what users notice, from the applications' request metric ([#465](https://github.com/msavdert/obenhub/issues/465)) ([e3f50ce](https://github.com/msavdert/obenhub/commit/e3f50cee6c687337c504586fc504a6a26576ab52))
* **agent:** the diagnosis event says when a related alert was last notified ([#483](https://github.com/msavdert/obenhub/issues/483)) ([64dd814](https://github.com/msavdert/obenhub/commit/64dd81420eb6a99ae410afdd58a68e68899a8006))
* **alerting:** alerts that describe a state repeat once a day, end of life is one per cluster ([#497](https://github.com/msavdert/obenhub/issues/497)) ([206801d](https://github.com/msavdert/obenhub/commit/206801d841f38f0f5299719413ab83a3050fc30b))
* **homelab:** an event watcher in the stack of the long-running targets ([#540](https://github.com/msavdert/obenhub/issues/540)) ([a1918f5](https://github.com/msavdert/obenhub/commit/a1918f51c26097c93522fb488b9bafb9c8541299))
* **host:** alert when a disk will be full within 4 hours ([#455](https://github.com/msavdert/obenhub/issues/455)) ([85b776a](https://github.com/msavdert/obenhub/commit/85b776a902fa1787dc9ea39e1909a4c5a238cbd4))
* **host:** alert when another week like the last one fills a filesystem, growth panels ([#471](https://github.com/msavdert/obenhub/issues/471)) ([dd24260](https://github.com/msavdert/obenhub/commit/dd24260e77fb0a19715264a7f395dbbb5e4279d1))
* **host:** alerts for a disk that became slow and for one that stopped ([#504](https://github.com/msavdert/obenhub/issues/504)) ([2ef0d3a](https://github.com/msavdert/obenhub/commit/2ef0d3acd5847e47b251aa1fa85e49b94d7c0f18))
* **host:** alerts for a host without CPU left and for swap that is read back ([#501](https://github.com/msavdert/obenhub/issues/501)) ([f4a40b9](https://github.com/msavdert/obenhub/commit/f4a40b9eca34568c9349647067c5f8959ea909c9))
* **host:** alerts for a systemd unit that does not stay up and for missing file descriptors ([#508](https://github.com/msavdert/obenhub/issues/508)) ([d4086b4](https://github.com/msavdert/obenhub/commit/d4086b4eff7c78d6cb0638e4b9ada1717bc4d927))
* **host:** alerts for exhausted inodes, a read-only filesystem and one the kernel stopped ([#500](https://github.com/msavdert/obenhub/issues/500)) ([e4ef57b](https://github.com/msavdert/obenhub/commit/e4ef57b31abe351ac0d5fa632f591dc61e0d7cf8))
* **host:** alerts for network errors and for a clock that is wrong or not synchronised ([#505](https://github.com/msavdert/obenhub/issues/505)) ([29ae0bd](https://github.com/msavdert/obenhub/commit/29ae0bd278ab305a99ee5049ec7b5a4ec8c631e1))
* **host:** an alert for network errors that stay under 1 % or pause, and a scenario for file descriptors ([#514](https://github.com/msavdert/obenhub/issues/514)) ([8f95641](https://github.com/msavdert/obenhub/commit/8f95641fb9032c0e5932f741d11212abeed7117f))
* **lab:** a prepared transaction nobody finishes fires PostgresSnapshotHeldTooLong ([#475](https://github.com/msavdert/obenhub/issues/475)) ([8f2b4fa](https://github.com/msavdert/obenhub/commit/8f2b4fae90ddaeacffdfc6f8ef880f8b525e924a))
* **lab:** a scenario can run as a planned incident beside Acme's load ([#478](https://github.com/msavdert/obenhub/issues/478)) ([cf7d0a3](https://github.com/msavdert/obenhub/commit/cf7d0a3d0441b847c19f4623f08d89f0878d7f01))
* **lab:** lock and sequence records in stage3, pgha and k8s ([#440](https://github.com/msavdert/obenhub/issues/440)) ([f75d571](https://github.com/msavdert/obenhub/commit/f75d5714f39faed8412cc995a3789702e663f10b))
* **lab:** top statements in stage3, pgha and k8s ([#438](https://github.com/msavdert/obenhub/issues/438)) ([9c46438](https://github.com/msavdert/obenhub/commit/9c4643827a6aeaf4ec125f7bb9eeac817b3ad744))
* **lab:** variants of Acme's incident and an event without earlier changes ([#464](https://github.com/msavdert/obenhub/issues/464)) ([1593b00](https://github.com/msavdert/obenhub/commit/1593b0019152e66d03b5457beb9c58915cc72d9c))
* **oracle:** a critical alert for a recovery area that is nearly full, and a scenario for both levels ([#516](https://github.com/msavdert/obenhub/issues/516)) ([5d3066c](https://github.com/msavdert/obenhub/commit/5d3066c325f1134ff6d6ea14039533a4d2ac688f))
* **oracle:** an alert for a pluggable database that is not open, and evidence for the recovery area ([#517](https://github.com/msavdert/obenhub/issues/517)) ([f2f5a5c](https://github.com/msavdert/obenhub/commit/f2f5a5cdd7c570ccaa080eec8cbb5a35dd6d0e89))
* **oracle:** an alert for an old level 0 backup, and evidence for the closed pluggable database ([#518](https://github.com/msavdert/obenhub/issues/518)) ([e243b62](https://github.com/msavdert/obenhub/commit/e243b62eceed1f1415460013b74131b133bb6def))
* **oracle:** backups taken on a physical standby are seen ([#519](https://github.com/msavdert/obenhub/issues/519)) ([af2b834](https://github.com/msavdert/obenhub/commit/af2b8342baf55555b9b2d9359a2cbbb5f4031533))
* **oracle:** locked accounts that are still tried, accounts that become locked, sessions near the profile limit ([#528](https://github.com/msavdert/obenhub/issues/528)) ([b5772e4](https://github.com/msavdert/obenhub/commit/b5772e42680e7e937c8a179360379bfba9ff377b))
* **oracle:** restore validations are watched, and BACKUP VALIDATE is no backup ([#520](https://github.com/msavdert/obenhub/issues/520)) ([d98d232](https://github.com/msavdert/obenhub/commit/d98d232a2e1600b1b184e064c50ab6e6cad09479))
* **oracle:** who blocks whom and what the active sessions wait for, as log records ([#521](https://github.com/msavdert/obenhub/issues/521)) ([0bd2779](https://github.com/msavdert/obenhub/commit/0bd277994fc696145a64087df5da8c4346d8e99b))
* **packs:** secrets in server logs are cut by default, CloudNativePG's log fields take the jsonlog names ([#533](https://github.com/msavdert/obenhub/issues/533)) ([d805148](https://github.com/msavdert/obenhub/commit/d805148b1595b97662b3152da980869260779598))
* **pgbouncer:** PgBouncer's own log reaches the log store and the event ([#541](https://github.com/msavdert/obenhub/issues/541)) ([1ec4716](https://github.com/msavdert/obenhub/commit/1ec4716ab6e7b9936f9b6d1e860b9a5895d5e5ef))
* **postgresql:** a server certificate that runs out fires PostgresCertificateExpiring ([#486](https://github.com/msavdert/obenhub/issues/486)) ([2b3368f](https://github.com/msavdert/obenhub/commit/2b3368f35b1dc1752ebf52b38454084e99bb3dde))
* **postgresql:** a server that is down and a cluster without a primary are reported within two minutes ([#480](https://github.com/msavdert/obenhub/issues/480)) ([c8c95e0](https://github.com/msavdert/obenhub/commit/c8c95e0ad514bf5fa42d2e6039d8a72b9c5b7642))
* **postgresql:** a standby on another minor release or with other extension files is reported ([#488](https://github.com/msavdert/obenhub/issues/488)) ([1764fdc](https://github.com/msavdert/obenhub/commit/1764fdc89f0e83fa9cba748e0e75e7c4ac1ce4fa))
* **postgresql:** a statistics reset and a major version near its end of life are reported ([#490](https://github.com/msavdert/obenhub/issues/490)) ([1b95b5c](https://github.com/msavdert/obenhub/commit/1b95b5c775b04488cb26babcfcd118b0a497bc3c))
* **postgresql:** activity samples by statement and wait event ([#433](https://github.com/msavdert/obenhub/issues/433)) ([47f3e3b](https://github.com/msavdert/obenhub/commit/47f3e3b2175df95722ad47508c1006bc53b1525a))
* **postgresql:** alert on a restart and on a crash the postmaster survives ([#454](https://github.com/msavdert/obenhub/issues/454)) ([515af38](https://github.com/msavdert/obenhub/commit/515af38b1cd8d1f99635dc43dd6e77516c303274))
* **postgresql:** alert on replication lag in time ([#432](https://github.com/msavdert/obenhub/issues/432)) ([847f988](https://github.com/msavdert/obenhub/commit/847f988f185c0df440c539db147e88ad2f8c5364))
* **postgresql:** alert on WAL spikes ([#448](https://github.com/msavdert/obenhub/issues/448)) ([18baa2f](https://github.com/msavdert/obenhub/commit/18baa2f74a53dd3adeebc79fc80b77a91582fdd1))
* **postgresql:** alerts for a parameter that waits for a restart and a standby set differently ([#476](https://github.com/msavdert/obenhub/issues/476)) ([c7fc9c2](https://github.com/msavdert/obenhub/commit/c7fc9c2442eb73866e3365fc5ba71d67697663f8))
* **postgresql:** alerts name the right object, and a check that stops is reported ([#499](https://github.com/msavdert/obenhub/issues/499)) ([0c0b6df](https://github.com/msavdert/obenhub/commit/0c0b6dfd78d5e9637c82c10e4660e2493a7ebb74))
* **postgresql:** an application that opens a new session for everything fires PostgresConnectionStorm ([#482](https://github.com/msavdert/obenhub/issues/482)) ([f9b6dbb](https://github.com/msavdert/obenhub/commit/f9b6dbb1ba22a3ccaf99851e01f86ec46a6dabbc))
* **postgresql:** an idle session that keeps an advisory lock fires PostgresAdvisoryLockHeld ([#485](https://github.com/msavdert/obenhub/issues/485)) ([9e9cf32](https://github.com/msavdert/obenhub/commit/9e9cf327d9e40767d4a5ad692461319dc005b447))
* **postgresql:** latency baseline against the same hour a day ago ([#427](https://github.com/msavdert/obenhub/issues/427)) ([aa66a5e](https://github.com/msavdert/obenhub/commit/aa66a5ee49c4785ba8e965efcb3332f1b44fc295))
* **postgresql:** lock records keep the lock clause ([#446](https://github.com/msavdert/obenhub/issues/446)) ([806af55](https://github.com/msavdert/obenhub/commit/806af55797b44f972f53eed179473d889b18dcb7))
* **postgresql:** recovery conflicts on standbys ([#447](https://github.com/msavdert/obenhub/issues/447)) ([f2cb1d0](https://github.com/msavdert/obenhub/commit/f2cb1d0ddcae626f7348a37183ca72195c3dec8c))
* **postgresql:** the dashboard shows how often the largest indexes were scanned ([#491](https://github.com/msavdert/obenhub/issues/491)) ([a903a53](https://github.com/msavdert/obenhub/commit/a903a5300655149be3f12d2534adafd3352f405c))
* **targets:** the box that hosts the labs is a second long-running target ([#525](https://github.com/msavdert/obenhub/issues/525)) ([f8d42c9](https://github.com/msavdert/obenhub/commit/f8d42c989c41ce4818cf29b404b2c69b531a6b99))


### Bug fixes

* **acme:** the daily report reads one index range per hour and does not spill ([#536](https://github.com/msavdert/obenhub/issues/536)) ([7f5335f](https://github.com/msavdert/obenhub/commit/7f5335f7605cb998f12e48a75054c1daf81a7624))
* **agent:** repeated DDL is one entry of the event, builder changes name their scenarios ([#474](https://github.com/msavdert/obenhub/issues/474)) ([b070ba8](https://github.com/msavdert/obenhub/commit/b070ba804a0700739d56df560f2db2ded9e88f08))
* **agent:** the diagnosis event knows the cluster of its alert; detection times judged over three runs ([#498](https://github.com/msavdert/obenhub/issues/498)) ([351bf78](https://github.com/msavdert/obenhub/commit/351bf782e73dcce2a5404381f04b4bea68e2be21))
* **dashboards:** one panel per id, and an idle hour on k8s is no failure ([#430](https://github.com/msavdert/obenhub/issues/430)) ([fd74c0e](https://github.com/msavdert/obenhub/commit/fd74c0ee6e9995a5cf73426e8a93e2383ee01542))
* **host:** HostCPUSaturated weighs today's load against yesterday's before it stays silent ([#511](https://github.com/msavdert/obenhub/issues/511)) ([ca57310](https://github.com/msavdert/obenhub/commit/ca57310aa0c0bbb4c019f30c481e4bbc7816d260))
* **host:** HostDiskStalled also reads the requests in flight, for kernels before 5.18 ([#510](https://github.com/msavdert/obenhub/issues/510)) ([a175137](https://github.com/msavdert/obenhub/commit/a17513731ec4654ef1de683aa021984048b4a03c))
* **host:** the four-hour disk forecast knows the nightly and the weekly backup ([#473](https://github.com/msavdert/obenhub/issues/473)) ([6138b0d](https://github.com/msavdert/obenhub/commit/6138b0d8aff93906c7ef1ba281c6bbfd2c0eca23))
* **lab:** permission-revoked expects the server version among the vanished metrics ([#496](https://github.com/msavdert/obenhub/issues/496)) ([8378691](https://github.com/msavdert/obenhub/commit/8378691b47933afe6dbce44cefde2b5e28975e07))
* **lab:** PostgreSQL dashboard in stage3 and a log check per instance ([#443](https://github.com/msavdert/obenhub/issues/443)) ([c54a557](https://github.com/msavdert/obenhub/commit/c54a5572f32650fb53f98414792bac81b54d0c13))
* **lab:** slice1 bundles small files in its backups, so a full one no longer fires PgBackRestBackupStale ([#479](https://github.com/msavdert/obenhub/issues/479)) ([14da6b7](https://github.com/msavdert/obenhub/commit/14da6b7813767ab0f6619df4595a484cb7a674dd))
* **lab:** stage3's image keeps its id between builds ([#444](https://github.com/msavdert/obenhub/issues/444)) ([cd31742](https://github.com/msavdert/obenhub/commit/cd3174275b70bf7f1934260f2056edcef5c82103))
* **patroni:** a handover with a stopped PostgreSQL does not page as a lost primary ([#523](https://github.com/msavdert/obenhub/issues/523)) ([98d81ab](https://github.com/msavdert/obenhub/commit/98d81ab34aeedcdaf72194851b6b24e5bc5f185e))
* **patroni:** the no-primary alert waits longer while a member is missing ([#507](https://github.com/msavdert/obenhub/issues/507)) ([03299b3](https://github.com/msavdert/obenhub/commit/03299b305810b81ba389f20909037126983075ca))
* **postgresql:** a standby left without replication slots no longer fires PostgresSeriesVanished ([#494](https://github.com/msavdert/obenhub/issues/494)) ([21dd2d9](https://github.com/msavdert/obenhub/commit/21dd2d9e0d3f8c4823ffa8254d6663a2af6ffb9e))
* **postgresql:** baselines survive a pod recreation ([#445](https://github.com/msavdert/obenhub/issues/445)) ([200efce](https://github.com/msavdert/obenhub/commit/200efceb4ed47f61e25bf888ae896f4f69dd5db8))
* **postgresql:** office hours are usual on Mondays too ([#451](https://github.com/msavdert/obenhub/issues/451)) ([a33dc01](https://github.com/msavdert/obenhub/commit/a33dc0188a2ca0dafbabedfd655218d84af4089c))
* **postgresql:** PostgresConnectionStorm knows a nightly job, a daily restart and the working week ([#495](https://github.com/msavdert/obenhub/issues/495)) ([5c99489](https://github.com/msavdert/obenhub/commit/5c994894fa50ba07b7fbc8a08a4ea9cd4ced9023))
* **postgresql:** show every standby's replay age on the delay panel ([#434](https://github.com/msavdert/obenhub/issues/434)) ([5db8f5d](https://github.com/msavdert/obenhub/commit/5db8f5d863f1b83776b61208b727ed4902dcc9d9))


### Documentation

* evidence and corrections from the review of 2026-12-26 ([#442](https://github.com/msavdert/obenhub/issues/442)) ([bffa110](https://github.com/msavdert/obenhub/commit/bffa110d3e84d6fe56885e164c2689d13067a2cd))
* **lab:** evidence for the top statements in every PostgreSQL lab ([#439](https://github.com/msavdert/obenhub/issues/439)) ([140cc87](https://github.com/msavdert/obenhub/commit/140cc87bfdf01bb6d4d598407d4d17808fb4612d))
* **postgresql:** evidence for PostgresFatalErrors ([#437](https://github.com/msavdert/obenhub/issues/437)) ([d1992fc](https://github.com/msavdert/obenhub/commit/d1992fcb07f087673cff81f2b12c093c59c8c272))
* **postgresql:** evidence for the activity samples ([#435](https://github.com/msavdert/obenhub/issues/435)) ([699ce13](https://github.com/msavdert/obenhub/commit/699ce13928afe2c380d77895de8478acb75342c9))
* **postgresql:** evidence for the latency baseline of the day before ([#431](https://github.com/msavdert/obenhub/issues/431)) ([27044b8](https://github.com/msavdert/obenhub/commit/27044b89b06cadbc294b732e803f88b82e90b59c))
* **postgresql:** evidence for the lock and sequence records in every lab ([#441](https://github.com/msavdert/obenhub/issues/441)) ([e19fcf5](https://github.com/msavdert/obenhub/commit/e19fcf54d3e4deaa920112a895f1052f91de8b43))
* **roadmap:** incident variants, request metric and data marker are done ([#466](https://github.com/msavdert/obenhub/issues/466)) ([7a334fe](https://github.com/msavdert/obenhub/commit/7a334fe2be8c2645e27777f0123c8df8a0b997f2))
* **roadmap:** settings drift is proven, the two slow alerts come next ([#477](https://github.com/msavdert/obenhub/issues/477)) ([b40e1bb](https://github.com/msavdert/obenhub/commit/b40e1bb4d00d4577edce0941773b950c5af28b18))
* **roadmap:** the disk forecast replayed, upstream candidates searched ([#539](https://github.com/msavdert/obenhub/issues/539)) ([80a98ce](https://github.com/msavdert/obenhub/commit/80a98ce09cb95317d7c527677fdc1f1383ba6aa2))
* **roadmap:** the drafted skills are graded with and without ([#470](https://github.com/msavdert/obenhub/issues/470)) ([cbbc0be](https://github.com/msavdert/obenhub/commit/cbbc0bec9d391ac50797df404deea1768d1bde16))
* **roadmap:** what the review round of 2026-12-29 changes ([#493](https://github.com/msavdert/obenhub/issues/493)) ([86ec7ee](https://github.com/msavdert/obenhub/commit/86ec7eebbc17fb74a2e7d82f76adac2da2618cba))
* **roadmap:** what the seven days of the standing loop waited for is there ([#535](https://github.com/msavdert/obenhub/issues/535)) ([e83ec91](https://github.com/msavdert/obenhub/commit/e83ec9176a4a79f6d46e83b7d978d03c9b6f81a3))
* the full check runs in CI only ([#452](https://github.com/msavdert/obenhub/issues/452)) ([8aa31b3](https://github.com/msavdert/obenhub/commit/8aa31b350890c1fa78a510953743193023ce37c1))
* the owner's answers to the review round of 2026-12-26 ([#449](https://github.com/msavdert/obenhub/issues/449)) ([112e5ff](https://github.com/msavdert/obenhub/commit/112e5ffdd677091e749c34c08f3833ab3c1a3c02))

## [0.32.0](https://github.com/msavdert/obenhub/compare/v0.31.0...v0.32.0) (2026-12-25)


### Features

* **agent:** a local model answers from recorded diagnosis events ([#402](https://github.com/msavdert/obenhub/issues/402)) ([35090e0](https://github.com/msavdert/obenhub/commit/35090e05b4bf254f69418db15da7908a6325f271))
* **agent:** archiver-failing evaluated again and an evidence check without a model ([#379](https://github.com/msavdert/obenhub/issues/379)) ([334dc73](https://github.com/msavdert/obenhub/commit/334dc735dc390e164d9aa86c9dc0a3a1ef7635e0))
* **agent:** change records and sequence names in the diagnosis event ([#414](https://github.com/msavdert/obenhub/issues/414)) ([02e09ed](https://github.com/msavdert/obenhub/commit/02e09ed478a48fa535d6f0d7076586d5f9f8244f))
* **agent:** date the first lock wait and say what two lists cover ([#422](https://github.com/msavdert/obenhub/issues/422)) ([18af2ed](https://github.com/msavdert/obenhub/commit/18af2edd0b41704a5aa17c59828048ea53fc2be0))
* **agent:** diagnosis event v1 for PostgreSQL alerts (L1 code) ([#373](https://github.com/msavdert/obenhub/issues/373)) ([6580a3c](https://github.com/msavdert/obenhub/commit/6580a3c623cd4aba37063b677abd18f8c0b42b90))
* **agent:** five hard scenarios with answer keys for the evaluation ([#380](https://github.com/msavdert/obenhub/issues/380)) ([47ba8e7](https://github.com/msavdert/obenhub/commit/47ba8e7915a15f3ad92e78024c60f13a75349414))
* **agent:** HolmesGPT evaluation on slice1 (L2) ([#374](https://github.com/msavdert/obenhub/issues/374)) ([0e83712](https://github.com/msavdert/obenhub/commit/0e837125f865add17532fd967f442b6771fe8937))
* **agent:** mask SQL literals and say what the event searched ([#420](https://github.com/msavdert/obenhub/issues/420)) ([c89d3ff](https://github.com/msavdert/obenhub/commit/c89d3ffe45360a1276ae9b3240dd5b93ff42513f))
* **agent:** one entry per Oracle statement in the diagnosis event ([#426](https://github.com/msavdert/obenhub/issues/426)) ([9d761d8](https://github.com/msavdert/obenhub/commit/9d761d82061623364f1f499f384a862d4f8a18bc))
* **agent:** Oracle logs and changes in the diagnosis event ([#416](https://github.com/msavdert/obenhub/issues/416)) ([d4aaa66](https://github.com/msavdert/obenhub/commit/d4aaa669b848a8d343afe4be3042a968c043271c))
* **agent:** run Claude Code on the person's subscription ([#391](https://github.com/msavdert/obenhub/issues/391)) ([d6b4242](https://github.com/msavdert/obenhub/commit/d6b424226a61efab9e78188c997a91d241adc4ff))
* **agent:** run the evaluation through HolmesGPT, Claude Code and agy ([#390](https://github.com/msavdert/obenhub/issues/390)) ([fa7cb44](https://github.com/msavdert/obenhub/commit/fa7cb4446497315fcf2d88a225b89e358b400e73))
* **agent:** the judge can run on a Claude Code subscription ([#405](https://github.com/msavdert/obenhub/issues/405)) ([1f46cea](https://github.com/msavdert/obenhub/commit/1f46ceaf9276b0d79e556e80aa0a6dc50573b204))
* **deploy:** evaluate the packs' log rules in deploy/compose ([#346](https://github.com/msavdert/obenhub/issues/346)) ([d05083f](https://github.com/msavdert/obenhub/commit/d05083fa89ed39e2761184ac88eaaf51b549810c))
* **k8s:** expect database instances by count, not by pod name ([#361](https://github.com/msavdert/obenhub/issues/361)) ([36111d9](https://github.com/msavdert/obenhub/commit/36111d9e27812ae92767f4bacf9eff982128d101))
* **lab:** account for client writes in the failover scenarios ([#342](https://github.com/msavdert/obenhub/issues/342)) ([dcab426](https://github.com/msavdert/obenhub/commit/dcab426aee3d567e5411a9ece951c54f7f6dd9e2))
* **lab:** Acme's order system on slice 1 ([#406](https://github.com/msavdert/obenhub/issues/406)) ([fa8ac37](https://github.com/msavdert/obenhub/commit/fa8ac3758c768b4ddb19fd391645c05307531da3))
* **lab:** collect archive_command errors in slice1 ([#376](https://github.com/msavdert/obenhub/issues/376)) ([b044748](https://github.com/msavdert/obenhub/commit/b0447486cad1d89f1ce0039a63429a78ddebac46))
* **lab:** give the Oracle lab a suite lock of its own ([#395](https://github.com/msavdert/obenhub/issues/395)) ([4fd1138](https://github.com/msavdert/obenhub/commit/4fd1138a2f7dc601e840c3bd95442698716abed2))
* **lab:** move pgha and stage3 to Patroni 5.0.0 ([#383](https://github.com/msavdert/obenhub/issues/383)) ([527bc30](https://github.com/msavdert/obenhub/commit/527bc3036c2aba1bc949df3abdf4944a8902196b))
* **lab:** PostgreSQL full filesystem and held xmin horizon scenarios ([#343](https://github.com/msavdert/obenhub/issues/343)) ([ebeee69](https://github.com/msavdert/obenhub/commit/ebeee69d5db36012554c2045df3db0eb273d5bdb))
* **lab:** print detection times and hold critical alerts to 300 s ([#423](https://github.com/msavdert/obenhub/issues/423)) ([0820991](https://github.com/msavdert/obenhub/commit/08209912ed94a447671a73e14fefc4bb19349174))
* **lab:** scenario failsafe-active for the Patroni labs ([#400](https://github.com/msavdert/obenhub/issues/400)) ([52a86bd](https://github.com/msavdert/obenhub/commit/52a86bd6988bf0d296990ad4e6dedba66c22e08e))
* **oracle:** monitor a database with no standby without SYSDG ([#359](https://github.com/msavdert/obenhub/issues/359)) ([cd65615](https://github.com/msavdert/obenhub/commit/cd656152a26ca5a0d593f70fa9f446d10e758e3d))
* **oracle:** planned switchover, redo gap, pair down and corrupt block scenarios ([#344](https://github.com/msavdert/obenhub/issues/344)) ([cb3262a](https://github.com/msavdert/obenhub/commit/cb3262a49eb9dbd208450fd8b0ccaa50f91df646))
* **oracle:** primary-only queries follow the primary through a role service ([#364](https://github.com/msavdert/obenhub/issues/364)) ([81a3332](https://github.com/msavdert/obenhub/commit/81a3332edca51ef280ca565e126f3cdd6bb66725))
* **patroni:** alert on REST API certificate expiry, show failsafe and failover priority ([#384](https://github.com/msavdert/obenhub/issues/384)) ([6835c17](https://github.com/msavdert/obenhub/commit/6835c17ea161097a8cb789dda5950b5b16e10c32))
* **postgresql:** alert for temporary file spills ([#410](https://github.com/msavdert/obenhub/issues/410)) ([6958081](https://github.com/msavdert/obenhub/commit/6958081f3ca76ee9e11fe801c33cd458e8aa775a))
* **postgresql:** alerts for PANIC, FATAL and data corruption ([#412](https://github.com/msavdert/obenhub/issues/412)) ([5b8c212](https://github.com/msavdert/obenhub/commit/5b8c212c1db54acfaac3dcb9069b9bb8a1d28fd3))
* **postgresql:** alerts for slow statements and rolled back transactions ([#408](https://github.com/msavdert/obenhub/issues/408)) ([4fa7779](https://github.com/msavdert/obenhub/commit/4fa77794b942b0304e7457e6dd1f3a9d317a6c4c))
* **postgresql:** generated query files for PostgreSQL 15 and 16 ([#349](https://github.com/msavdert/obenhub/issues/349)) ([e96055a](https://github.com/msavdert/obenhub/commit/e96055a63f680240bbcf864fae31c1677c0e7799))
* **postgresql:** I/O latency and cache hit ratio ([#417](https://github.com/msavdert/obenhub/issues/417)) ([376a357](https://github.com/msavdert/obenhub/commit/376a357653b56460669901e6e5c156aa29d9b7b8))
* **postgresql:** name the blocking session in lock records and the event ([#411](https://github.com/msavdert/obenhub/issues/411)) ([c41245d](https://github.com/msavdert/obenhub/commit/c41245d64fa2b670638cecfaed4ea8d3a6d2c66e))
* **postgresql:** replication slot and subscription series on PostgreSQL 15 and 16 ([#347](https://github.com/msavdert/obenhub/issues/347)) ([7939385](https://github.com/msavdert/obenhub/commit/79393850aa41947e8fe88162a44b29987202c105))


### Bug fixes

* **agent:** give agy's model the results that agy saves to a file ([#398](https://github.com/msavdert/obenhub/issues/398)) ([8352feb](https://github.com/msavdert/obenhub/commit/8352febbfe9b76c9f65c72fcb6072125536c09c6))
* **dashboards:** show role names in the state timelines ([#387](https://github.com/msavdert/obenhub/issues/387)) ([49037ed](https://github.com/msavdert/obenhub/commit/49037ed2cdf5183d39bdefbf3971130f3b0fb5fc))
* **k8s:** name the kubelet receiver kubelet_stats ([#356](https://github.com/msavdert/obenhub/issues/356)) ([7a2c9d1](https://github.com/msavdert/obenhub/commit/7a2c9d10f7cef0ec7714d03e5acdca5b21296961))
* **k8s:** recreate backend services that read a replaced mounted file ([#358](https://github.com/msavdert/obenhub/issues/358)) ([abfe92b](https://github.com/msavdert/obenhub/commit/abfe92b837950225183a142262a462559d7d4adc))
* **lab:** recreate stale mounted-file services in every lab bring-up ([#368](https://github.com/msavdert/obenhub/issues/368)) ([9fbe751](https://github.com/msavdert/obenhub/commit/9fbe7510bddeb60561a1c437ca3ed81284ed28ea))
* **oracle:** keep OracleNoPrimary firing with both databases down and read backup age per cluster ([#345](https://github.com/msavdert/obenhub/issues/345)) ([a93b290](https://github.com/msavdert/obenhub/commit/a93b29083efeea7c827d982ef1b5d0fef9497c84))
* **oracle:** mark the tablespace status panel as scenario-only ([#340](https://github.com/msavdert/obenhub/issues/340)) ([f1cd60d](https://github.com/msavdert/obenhub/commit/f1cd60dc49265c5e3be3e4d2b8f008224a9f22e3))
* **oracle:** read datafiles needing recovery apart from V$IR_FAILURE ([#360](https://github.com/msavdert/obenhub/issues/360)) ([f2f16c3](https://github.com/msavdert/obenhub/commit/f2f16c3da81ac7f859fd3001ed9478e38c2dcf8f))
* **packs:** alert descriptions state the limit in force ([#401](https://github.com/msavdert/obenhub/issues/401)) ([c0db717](https://github.com/msavdert/obenhub/commit/c0db717fe6bd8028dcd505da533f33c9a058f481))


### Performance

* **ci:** run vmalert unit test files in parallel ([#363](https://github.com/msavdert/obenhub/issues/363)) ([9f7c7df](https://github.com/msavdert/obenhub/commit/9f7c7df90fb8f004d37e7909e991b41dc803fa64))


### Documentation

* **adr:** 0012 LLM layer, a read-only agent with a memory repository ([#365](https://github.com/msavdert/obenhub/issues/365)) ([0c884cf](https://github.com/msavdert/obenhub/commit/0c884cfdd25051cd9ca578fc1186829a9f8cc2f2))
* **adr:** accept the LLM layer with a plan for a database SRE agent ([#378](https://github.com/msavdert/obenhub/issues/378)) ([3fbaa58](https://github.com/msavdert/obenhub/commit/3fbaa58e4d4063b0d6b6be2a720ee571cf4464c4))
* **adr:** activity samples come from the pack's own aggregate ([#425](https://github.com/msavdert/obenhub/issues/425)) ([042032b](https://github.com/msavdert/obenhub/commit/042032bc322edc8b221f9ce7c53df5e64b46fd22))
* **agent:** agy finds the cause of double-wal once it sees large results ([#399](https://github.com/msavdert/obenhub/issues/399)) ([58bcead](https://github.com/msavdert/obenhub/commit/58bceadd515ecfc542ca8e61f3831c3c6f8e602d))
* **agent:** evidence for change records and the repeated incident ([#415](https://github.com/msavdert/obenhub/issues/415)) ([6136bd2](https://github.com/msavdert/obenhub/commit/6136bd2802648e3c0c4142e9e78ff4b4d529149d))
* **agent:** results of the five hard scenarios ([#381](https://github.com/msavdert/obenhub/issues/381)) ([028cf46](https://github.com/msavdert/obenhub/commit/028cf46d407fa83afd7a99871cea1a434cf9731e))
* **agent:** results of the runner comparison ([#393](https://github.com/msavdert/obenhub/issues/393)) ([90d732f](https://github.com/msavdert/obenhub/commit/90d732f57368150b7abc0de5f4611fe2a9e84a1c))
* evidence of the full chain for 0.32.0 ([#421](https://github.com/msavdert/obenhub/issues/421)) ([5f66dd7](https://github.com/msavdert/obenhub/commit/5f66dd78c7be402b1ebd81f96b725fad441f5bc6))
* guide for upgrading Patroni 4 to 5 ([#389](https://github.com/msavdert/obenhub/issues/389)) ([3306cbc](https://github.com/msavdert/obenhub/commit/3306cbc5318ac08ffc3c3ef6ca1c8bd7b4efa620))
* **guides:** close the container and Kubernetes page gaps the reruns found ([#355](https://github.com/msavdert/obenhub/issues/355)) ([f755b29](https://github.com/msavdert/obenhub/commit/f755b29ddfee4a6b894b80a1635f92f4649c6531))
* **guides:** close the Kubernetes page gaps an install trial found ([#351](https://github.com/msavdert/obenhub/issues/351)) ([003f672](https://github.com/msavdert/obenhub/commit/003f6722df5bb0b0415289439cf5f02040db9522))
* **guides:** close the VM page gaps the install reruns found ([#354](https://github.com/msavdert/obenhub/issues/354)) ([d61fade](https://github.com/msavdert/obenhub/commit/d61fade8667d2f8a3ea7c96d09c5b62861801b9a))
* **guides:** close the VM page gaps two install trials found ([#352](https://github.com/msavdert/obenhub/issues/352)) ([84af45f](https://github.com/msavdert/obenhub/commit/84af45fd5758b9c3f4186354b9835260f9ad75ae))
* **guides:** fix three gaps an agent install trial found in the monitor guide ([#348](https://github.com/msavdert/obenhub/issues/348)) ([8642fec](https://github.com/msavdert/obenhub/commit/8642fec498b802f3a14d80fdd1e59e17dbb9d3be))
* **guides:** make the container page a durable install ([#353](https://github.com/msavdert/obenhub/issues/353)) ([2858f57](https://github.com/msavdert/obenhub/commit/2858f578bd625ee3983c5c984f3bf20dc369bcde))
* **k8s:** evidence of suite 7a2c9d1 after the kubelet_stats rename ([#357](https://github.com/msavdert/obenhub/issues/357)) ([d94c391](https://github.com/msavdert/obenhub/commit/d94c3918275f6eeb1b5178b797bf1fafef0aacb5))
* **lab:** evidence for the archive_command errors in slice1 ([#377](https://github.com/msavdert/obenhub/issues/377)) ([17c8942](https://github.com/msavdert/obenhub/commit/17c89426bc7317eef76ff7ab19e7ee50659729b9))
* narrow the roadmap and prove an item with its own scenarios ([#407](https://github.com/msavdert/obenhub/issues/407)) ([696a63a](https://github.com/msavdert/obenhub/commit/696a63ac59bc27602d4b0cbd580090b0c394f7f0))
* **oracle:** say where the Oracle packs mislead on RAC ([#424](https://github.com/msavdert/obenhub/issues/424)) ([8b60d5c](https://github.com/msavdert/obenhub/commit/8b60d5c689296bc541ff9247dcfb3a62fd060458))
* **postgresql:** evidence for I/O latency and the cache hit ratio ([#418](https://github.com/msavdert/obenhub/issues/418)) ([0c37858](https://github.com/msavdert/obenhub/commit/0c37858d47247a25aee59b9f4272b0f5ef398501))
* **postgresql:** evidence for lock records, spills and log alerts ([#413](https://github.com/msavdert/obenhub/issues/413)) ([97932c5](https://github.com/msavdert/obenhub/commit/97932c5ec625982c88ac45cbaad504ebcb501bb3))
* **postgresql:** evidence for slow statements and rolled back transactions ([#409](https://github.com/msavdert/obenhub/issues/409)) ([bf4720b](https://github.com/msavdert/obenhub/commit/bf4720b21eb5aa54db28d707f16df644c434b3fd))
* **roadmap:** adoption item 4 done in [#361](https://github.com/msavdert/obenhub/issues/361) ([#362](https://github.com/msavdert/obenhub/issues/362)) ([35b4cf4](https://github.com/msavdert/obenhub/commit/35b4cf412a17fc2cde1096994f7b85b53149950f))
* **roadmap:** findings and decisions of the first review round ([#419](https://github.com/msavdert/obenhub/issues/419)) ([f6cd0f3](https://github.com/msavdert/obenhub/commit/f6cd0f3dfcd0772468174e84662a0f62c13ac430))
* **roadmap:** L0 pre-test done, findings for L1 and L2 ([#371](https://github.com/msavdert/obenhub/issues/371)) ([48d5260](https://github.com/msavdert/obenhub/commit/48d52606ed1504c7b5395606e85a00881af0efef))
* **roadmap:** L2 done, archive_command errors are not collected ([#375](https://github.com/msavdert/obenhub/issues/375)) ([fea94e9](https://github.com/msavdert/obenhub/commit/fea94e9d08fe9c10c54bb67433e1c909ee5dc356))
* stand without the predecessor projects ([#386](https://github.com/msavdert/obenhub/issues/386)) ([b3d326f](https://github.com/msavdert/obenhub/commit/b3d326fffadd8b046f671661e1faa1ea8474e923))

## [0.31.0](https://github.com/msavdert/obenhub/compare/v0.30.0...v0.31.0) (2026-12-17)


### Features

* **oracle:** alert on failed logins from the unified audit trail ([#336](https://github.com/msavdert/obenhub/issues/336)) ([6052f35](https://github.com/msavdert/obenhub/commit/6052f351c596cba9839fdca7c0d560db7c29c31b))
* **oracle:** alert on parameter changes and unmet configuration standards ([#337](https://github.com/msavdert/obenhub/issues/337)) ([1bfb12e](https://github.com/msavdert/obenhub/commit/1bfb12e247054c199e0df63f387c706d58d73fcd))


### Documentation

* **oracle:** evidence of full suite 1bfb12e ([#339](https://github.com/msavdert/obenhub/issues/339)) ([c187b8e](https://github.com/msavdert/obenhub/commit/c187b8e1184264d2dd8ff5e065830a0e63befaf6))

## [0.30.0](https://github.com/msavdert/obenhub/compare/v0.29.0...v0.30.0) (2026-12-16)


### Features

* **oracle:** alert on offline tablespaces and datafiles near db_files ([#331](https://github.com/msavdert/obenhub/issues/331)) ([0223b34](https://github.com/msavdert/obenhub/commit/0223b3461a1e0b7c71af26ba660e2846e808ad87))
* **oracle:** alert on sessions idle for more than a day ([#334](https://github.com/msavdert/obenhub/issues/334)) ([2363d47](https://github.com/msavdert/obenhub/commit/2363d47e36f08ebb4e07f5efbf08e4660a4b8e6a))
* **oracle:** collect SYSAUX occupants and unified audit trail size ([#333](https://github.com/msavdert/obenhub/issues/333)) ([f8306d9](https://github.com/msavdert/obenhub/commit/f8306d9069c5809d822ff6c50c1fcbfadbbaed18))


### Documentation

* **oracle:** evidence of full suite 2363d47 ([#335](https://github.com/msavdert/obenhub/issues/335)) ([5f4daa3](https://github.com/msavdert/obenhub/commit/5f4daa3ccf1028b5b24bbb648f1a80276f8ae5cc))

## [0.29.0](https://github.com/msavdert/obenhub/compare/v0.28.0...v0.29.0) (2026-12-15)


### Features

* **oracle:** alert on old guaranteed restore points ([#329](https://github.com/msavdert/obenhub/issues/329)) ([2a2f68a](https://github.com/msavdert/obenhub/commit/2a2f68a1681eb374123fc12525403cf278e0358d))


### Documentation

* **homelab:** observation record of week 2026-W50 ([#327](https://github.com/msavdert/obenhub/issues/327)) ([323fbf0](https://github.com/msavdert/obenhub/commit/323fbf051fbda141bbc99305b904f62762368bda))
* **oracle:** evidence of full suite 2a2f68a ([#330](https://github.com/msavdert/obenhub/issues/330)) ([4f51d91](https://github.com/msavdert/obenhub/commit/4f51d9125ba0fb8ea43882801f56e31ddcae0b85))

## [0.28.0](https://github.com/msavdert/obenhub/compare/v0.27.0...v0.28.0) (2026-12-14)


### Features

* **oracle:** alert on stale optimizer statistics ([#324](https://github.com/msavdert/obenhub/issues/324)) ([e306862](https://github.com/msavdert/obenhub/commit/e306862621f74cb45a4b3ca3de372c6988877364))


### Documentation

* **oracle:** evidence of full suite e306862 ([#326](https://github.com/msavdert/obenhub/issues/326)) ([315542f](https://github.com/msavdert/obenhub/commit/315542fc0f5199c538249831ada338146f7ddb24))

## [0.27.0](https://github.com/msavdert/obenhub/compare/v0.26.0...v0.27.0) (2026-12-13)


### Features

* **oracle:** alert on invalid objects and unusable indexes ([#321](https://github.com/msavdert/obenhub/issues/321)) ([de057d4](https://github.com/msavdert/obenhub/commit/de057d462e2165a3c47596736d8e2c370b85bc1d))


### Documentation

* **oracle:** evidence of full suite de057d4 ([#323](https://github.com/msavdert/obenhub/issues/323)) ([8332930](https://github.com/msavdert/obenhub/commit/8332930c1be8dca8af30ab8e3023a49e995a7516))

## [0.26.0](https://github.com/msavdert/obenhub/compare/v0.25.1...v0.26.0) (2026-12-13)


### Features

* **oracle:** alert on failing, broken and over-long Scheduler jobs ([#319](https://github.com/msavdert/obenhub/issues/319)) ([4bd4df9](https://github.com/msavdert/obenhub/commit/4bd4df9cd40b4492270b8ae9f02b206b6d17d92e))


### Bug fixes

* **oracle:** mark the unindexed foreign key panel as scenario-only data ([#317](https://github.com/msavdert/obenhub/issues/317)) ([e7f5f99](https://github.com/msavdert/obenhub/commit/e7f5f99bd46e0eeb326648eee4deee66721e41f4))


### Documentation

* **oracle:** evidence of full suite 4bd4df9 ([#320](https://github.com/msavdert/obenhub/issues/320)) ([428d109](https://github.com/msavdert/obenhub/commit/428d109354e8f310a845cd3c73eb02c124f69fa4))

## [0.25.1](https://github.com/msavdert/obenhub/compare/v0.25.0...v0.25.1) (2026-12-12)


### Bug fixes

* **lab:** check the pgha PostgreSQL dashboard on the current Patroni leader ([#314](https://github.com/msavdert/obenhub/issues/314)) ([d05378e](https://github.com/msavdert/obenhub/commit/d05378e2ad865897d5adf22ca4d031b09e38cc98))
* **oracle:** read CDB_USERS once in the multi-plan query, stop the Collector session's PGA growth ([#313](https://github.com/msavdert/obenhub/issues/313)) ([6e9d8c8](https://github.com/msavdert/obenhub/commit/6e9d8c88b93e9abe9364f63dd70404600679d04a))
* **oracle:** wait for a foreign transaction in the long-scenario pre-flight ([#315](https://github.com/msavdert/obenhub/issues/315)) ([714b8ca](https://github.com/msavdert/obenhub/commit/714b8ca0ee5b503803468d3a921f45b93ccc0012))


### Documentation

* **k8s:** evidence of full suite 7497923, CloudNativePG 1.31.0 done ([#311](https://github.com/msavdert/obenhub/issues/311)) ([adbab52](https://github.com/msavdert/obenhub/commit/adbab528c644ee764e9490d4508144f641403d35))
* **k8s:** evidence of full suite d7d35a6, CloudNativePG 1.30.3 done ([#307](https://github.com/msavdert/obenhub/issues/307)) ([62b21ec](https://github.com/msavdert/obenhub/commit/62b21ec62e7aa2ed16571613dbb83a3821914ee1))
* **lab:** evidence of the post-update full chain at adbab52 ([#312](https://github.com/msavdert/obenhub/issues/312)) ([b197dc2](https://github.com/msavdert/obenhub/commit/b197dc2e071240efccf26cc98b011e1c62411c5e))
* **oracle:** evidence of full suite 714b8ca, failed suite 6e9d8c8 rows ([#316](https://github.com/msavdert/obenhub/issues/316)) ([b7938de](https://github.com/msavdert/obenhub/commit/b7938de4f3910cc3db8ca057f43949d4d8d29cec))

## [0.25.0](https://github.com/msavdert/obenhub/compare/v0.24.0...v0.25.0) (2026-12-11)


### Features

* **oracle:** cursor mutex contention and version count alerts ([#287](https://github.com/msavdert/obenhub/issues/287)) ([8400b7d](https://github.com/msavdert/obenhub/commit/8400b7d1461783be7f7699221a3b0cb5f5f5f291))
* **oracle:** memory signals and open cursors against open_cursors ([#299](https://github.com/msavdert/obenhub/issues/299)) ([84a6604](https://github.com/msavdert/obenhub/commit/84a66043cae3de233559a58b354270206425f66d))
* **oracle:** parallel downgrades to serial and redo buffer allocation retries ([#301](https://github.com/msavdert/obenhub/issues/301)) ([feff08a](https://github.com/msavdert/obenhub/commit/feff08aadec4fdd65b134c3fb800ad229f0a0a94))
* **oracle:** Resource Manager plan, consumer group CPU wait and throttling alert ([#281](https://github.com/msavdert/obenhub/issues/281)) ([70e5075](https://github.com/msavdert/obenhub/commit/70e507561c9ce22eee669b0f667e01cfbcae2e66))
* **oracle:** sequence contention alert and a sequence cache inventory ([#291](https://github.com/msavdert/obenhub/issues/291)) ([cd8ad7c](https://github.com/msavdert/obenhub/commit/cd8ad7cc4734041b6555578b17c08fd10345a0e9))
* **oracle:** TM lock contention alert and an unindexed foreign key inventory ([#285](https://github.com/msavdert/obenhub/issues/285)) ([78f1d17](https://github.com/msavdert/obenhub/commit/78f1d1755260bd62480c44d75848349804250f8d))
* **oracle:** top SQL event and statements with several plans ([#296](https://github.com/msavdert/obenhub/issues/296)) ([03219f3](https://github.com/msavdert/obenhub/commit/03219f3f9216a31491c9c8e770781d953bc9078b))
* **oracle:** wait class and event time, commit and single-block read latency ([#276](https://github.com/msavdert/obenhub/issues/276)) ([abd8e63](https://github.com/msavdert/obenhub/commit/abd8e632e77de874cab57fa7a12223bb47b61bed))
* **targets:** homelab target stack, Collector install and weekly windows ([#274](https://github.com/msavdert/obenhub/issues/274)) ([9b00b9f](https://github.com/msavdert/obenhub/commit/9b00b9fedbd3befe8d325462bf44ba9f021ffca2))


### Bug fixes

* **oracle:** count unindexed foreign keys per application owner ([#297](https://github.com/msavdert/obenhub/issues/297)) ([af26038](https://github.com/msavdert/obenhub/commit/af2603814f56e69ca59e25d9891e65017233a029))
* **oracle:** do not count the open maintenance window in the RM pre-flight ([#289](https://github.com/msavdert/obenhub/issues/289)) ([762a49f](https://github.com/msavdert/obenhub/commit/762a49fea4cdae3bff4231cc7d69c33aafb3addc))
* **oracle:** drop the redo buffer allocation retries alert ([#302](https://github.com/msavdert/obenhub/issues/302)) ([67b8016](https://github.com/msavdert/obenhub/commit/67b801638d42adea6a4bad8166c2101e3cf228a9))
* **oracle:** keep the slow-read table out of the buffer cache ([#292](https://github.com/msavdert/obenhub/issues/292)) ([711153c](https://github.com/msavdert/obenhub/commit/711153ca31a7757171ff8a75a79eb5b25f98bc0a))
* **oracle:** private-memory-exhausted breaches the instance PGA limit ([#278](https://github.com/msavdert/obenhub/issues/278)) ([688d1f1](https://github.com/msavdert/obenhub/commit/688d1f1f48d7fe7206685d9185d745c6e9f5fa6d))
* **oracle:** read the throttling alert's labels over 2 minutes, with retries ([#283](https://github.com/msavdert/obenhub/issues/283)) ([2badb76](https://github.com/msavdert/obenhub/commit/2badb76e77ec81b1f4bf160f9ce43662a123e382))
* **oracle:** retry the after-alert login check of processes-exhausted ([#293](https://github.com/msavdert/obenhub/issues/293)) ([b0e6972](https://github.com/msavdert/obenhub/commit/b0e697273619d4480fbdbea1146400cc74de983b))
* **oracle:** set the standby archivelog deletion policy on every backup run ([#290](https://github.com/msavdert/obenhub/issues/290)) ([e57e6da](https://github.com/msavdert/obenhub/commit/e57e6da7ea39888faa03b6784edc762101b702c4))
* **oracle:** wait for the load average in the sequence-contention pre-flight ([#294](https://github.com/msavdert/obenhub/issues/294)) ([0d3d95f](https://github.com/msavdert/obenhub/commit/0d3d95f4dcb8de9cfad5a0c64b0e6ad3c2664fef))


### Documentation

* **adr:** 0011 a long-running target - identity, stack and evidence ([#272](https://github.com/msavdert/obenhub/issues/272)) ([59608e7](https://github.com/msavdert/obenhub/commit/59608e7e59904208b9072770e2bf27338649dcf6))
* **agents:** full check once per branch, targeted checks for later fixes ([#288](https://github.com/msavdert/obenhub/issues/288)) ([981a5e1](https://github.com/msavdert/obenhub/commit/981a5e1abd95c97666915400f7ea075e3e85f63e))
* **k8s:** record suite k8s-20261206T120858Z-9b00b9f after the values split ([#277](https://github.com/msavdert/obenhub/issues/277)) ([6755030](https://github.com/msavdert/obenhub/commit/67550302520f4429c1c25ea31b0fc88b198e985b))
* **oracle:** evidence of full suite 67b8016 ([#304](https://github.com/msavdert/obenhub/issues/304)) ([b749c43](https://github.com/msavdert/obenhub/commit/b749c43694d3b8bf531343bf645e4bd23f0e9f43))
* **oracle:** evidence of full suite 84a6604 ([#300](https://github.com/msavdert/obenhub/issues/300)) ([4dd0e45](https://github.com/msavdert/obenhub/commit/4dd0e45ac6af3def43baa6e238f8af4515551306))
* **oracle:** evidence of full suite af26038 ([#298](https://github.com/msavdert/obenhub/issues/298)) ([38511b8](https://github.com/msavdert/obenhub/commit/38511b83f3397db7010ee38ef835d046a4401f81))
* **oracle:** evidence of suite 0d3d95f and the PDB19 scheduler time zone ([#295](https://github.com/msavdert/obenhub/issues/295)) ([f915e4c](https://github.com/msavdert/obenhub/commit/f915e4c4a175e47a32f48ddeef894a673fae9122))
* **oracle:** record suite oracle-20261207T053106Z-2badb76 and two failed suites ([#284](https://github.com/msavdert/obenhub/issues/284)) ([dce3c62](https://github.com/msavdert/obenhub/commit/dce3c62804c55976fc31a33cffb479d85de7a951))
* **oracle:** record suite oracle-20261207T123136Z-78f1d17 ([#286](https://github.com/msavdert/obenhub/issues/286)) ([b0c6c6f](https://github.com/msavdert/obenhub/commit/b0c6c6fdbaf1b14f1a2783e22d11d849aa7c40a2))
* **roadmap:** client-side write accounting and the CloudNativePG 1.30.3 and 1.31 upgrade ([#303](https://github.com/msavdert/obenhub/issues/303)) ([3151590](https://github.com/msavdert/obenhub/commit/31515907123ccfadc11925e2bccbdc754b904030))
* **roadmap:** homelab target backend and Collector in place, observation running ([#275](https://github.com/msavdert/obenhub/issues/275)) ([0aea4b8](https://github.com/msavdert/obenhub/commit/0aea4b83deff747ba627956aed9125038d73838b))
* **roadmap:** Oracle tier 2 done ([#305](https://github.com/msavdert/obenhub/issues/305)) ([6ba3142](https://github.com/msavdert/obenhub/commit/6ba3142e86b582a31cbea921a72416a69e478e57))

## [0.24.0](https://github.com/msavdert/obenhub/compare/v0.23.0...v0.24.0) (2026-12-06)


### Features

* **oracle:** alert on expiring and not-open accounts ([#257](https://github.com/msavdert/obenhub/issues/257)) ([ffb81eb](https://github.com/msavdert/obenhub/commit/ffb81eb31fd57a53999f48353604b8d1f0a14616))
* **oracle:** alert on long open transactions and long active calls ([#263](https://github.com/msavdert/obenhub/issues/263)) ([203126e](https://github.com/msavdert/obenhub/commit/203126e63794671085e9e6f703c3dedad5e9f2d3))
* **oracle:** alert on ORA-04031 and on ORA-04030 / ORA-04036 in the alert log ([#269](https://github.com/msavdert/obenhub/issues/269)) ([ead11bc](https://github.com/msavdert/obenhub/commit/ead11bc20df45429d5e1795f745db1f8e138799a))
* **oracle:** alert on redo log switch rate, no reusable group and redo waits ([#266](https://github.com/msavdert/obenhub/issues/266)) ([e8a11e6](https://github.com/msavdert/obenhub/commit/e8a11e65354466b2984f506c5f7bb806040f7787))
* **oracle:** alert on resource limits near their ceiling ([#259](https://github.com/msavdert/obenhub/issues/259)) ([2e8777e](https://github.com/msavdert/obenhub/commit/2e8777e840326b23c302b163a4b1fa8b8556045a))
* **oracle:** alert on suspended resumable statements and ORA-01555 ([#261](https://github.com/msavdert/obenhub/issues/261)) ([a6f8e66](https://github.com/msavdert/obenhub/commit/a6f8e66c4af4cb307182a52d8acb69bb842861c0))
* **oracle:** archivelog and force logging alerts on the Data Guard primary ([#248](https://github.com/msavdert/obenhub/issues/248)) ([4bf8977](https://github.com/msavdert/obenhub/commit/4bf89779ff9017de58384bbac5d08cb04188c725))
* **oracle:** instance restart and primary-not-read-write alerts ([#247](https://github.com/msavdert/obenhub/issues/247)) ([60aabc1](https://github.com/msavdert/obenhub/commit/60aabc1ad91309c5e5d73c45526c227d3aa7c7a4))
* **oracle:** recovery signals on the Data Guard primary ([#251](https://github.com/msavdert/obenhub/issues/251)) ([97870bd](https://github.com/msavdert/obenhub/commit/97870bdf08aa15dec8c8c13b0f13bbabfebf91b6))


### Bug fixes

* **lab:** checkpoint after the oracle redo generator stops ([#267](https://github.com/msavdert/obenhub/issues/267)) ([6d72309](https://github.com/msavdert/obenhub/commit/6d7230992511c777dcde24ab095375ea4203ad62))
* **lab:** checkpoint at the end of the oracle redo reverts ([#268](https://github.com/msavdert/obenhub/issues/268)) ([1a0d3bc](https://github.com/msavdert/obenhub/commit/1a0d3bce0590c53d868ac8d253e66b4deb7476ac))
* **oracle:** alert only when no non-current redo group is archived ([#270](https://github.com/msavdert/obenhub/issues/270)) ([0cbe5b2](https://github.com/msavdert/obenhub/commit/0cbe5b2392eb3f328a6b77538716e51f50170a62))
* **oracle:** judge the corrupt-block inject by the corruption row ([#255](https://github.com/msavdert/obenhub/issues/255)) ([5aa54fa](https://github.com/msavdert/obenhub/commit/5aa54fa2d56b4fba5877dccf9ea442b3b03dd5ad))
* **oracle:** make primary-corrupt-block executable ([#253](https://github.com/msavdert/obenhub/issues/253)) ([0c2786d](https://github.com/msavdert/obenhub/commit/0c2786d783928c195a05845c5844d2e13050bae3))
* **oracle:** read the corrupt-block location without ORA-00937 ([#254](https://github.com/msavdert/obenhub/issues/254)) ([0b6fa3c](https://github.com/msavdert/obenhub/commit/0b6fa3c73650f6713a8787b1bfad1171a7b38cb8))


### Documentation

* **adr:** 0010 records the verbatim licence check of the metric views ([#245](https://github.com/msavdert/obenhub/issues/245)) ([195dce0](https://github.com/msavdert/obenhub/commit/195dce04aa330c137c9392036f305e6ba8a85422))
* **adr:** record that SCN headroom is not pack-free ([#265](https://github.com/msavdert/obenhub/issues/265)) ([d3d42fa](https://github.com/msavdert/obenhub/commit/d3d42fa55fbec0c91811f1aa2630d0cd2bcac2bd))
* **oracle:** record suite oracle-20261206T011053Z-0cbe5b2 for redo, archiver and PGA scenarios ([#271](https://github.com/msavdert/obenhub/issues/271)) ([5f8ddd3](https://github.com/msavdert/obenhub/commit/5f8ddd334f3585b02710aeb9f1b2b4e4016b3afc))

## [0.23.0](https://github.com/msavdert/obenhub/compare/v0.22.0...v0.23.0) (2026-12-03)


### Features

* **lab:** Autonomous Database as an oracledb receiver target (lab/adb) ([#235](https://github.com/msavdert/obenhub/issues/235)) ([e7e0551](https://github.com/msavdert/obenhub/commit/e7e055121fdb650b0fc45847bad4e82d69bb2d3b))
* **lab:** gradual ramp scenarios for connection and client saturation (F8) ([#240](https://github.com/msavdert/obenhub/issues/240)) ([08c5c32](https://github.com/msavdert/obenhub/commit/08c5c325f4def4b18b50f27376e600e4833cb4bd))
* **lab:** record alert lead time before client impact (F7) ([#234](https://github.com/msavdert/obenhub/issues/234)) ([3c0951e](https://github.com/msavdert/obenhub/commit/3c0951e375fe1ce6d9dc5968618dbd935db6b00c))


### Bug fixes

* **lab:** give the top-query marker a per-run query id ([#237](https://github.com/msavdert/obenhub/issues/237)) ([313ceb1](https://github.com/msavdert/obenhub/commit/313ceb1a9d7870aa285cbce4e324831c767db20a))
* **lab:** silence OracleBackupMissing in the ADB lab and keep the first evidence ([#236](https://github.com/msavdert/obenhub/issues/236)) ([25a1a8d](https://github.com/msavdert/obenhub/commit/25a1a8dcf23c01d24f88d5b94ff41ef93081b4ee))


### Documentation

* **adr:** 0010 Oracle depth, the signal catalogue and its order ([#243](https://github.com/msavdert/obenhub/issues/243)) ([b77d193](https://github.com/msavdert/obenhub/commit/b77d1933f7c4f179bf7b237fee5dbb3f2aa2ae7f))
* F8 evidence on slice1, the 1.0 criterion and an upstream candidate ([#241](https://github.com/msavdert/obenhub/issues/241)) ([2b23785](https://github.com/msavdert/obenhub/commit/2b2378533f1b4a8d4e99073a694c1225f558c989))
* **guides:** fix the VM guide where a newcomer stopped ([#242](https://github.com/msavdert/obenhub/issues/242)) ([26aa36c](https://github.com/msavdert/obenhub/commit/26aa36c300bf666f00374f4e60240d9f15436f23))
* **lab:** ADB evidence on main and the Managed Oracle item closed ([#238](https://github.com/msavdert/obenhub/issues/238)) ([b95de55](https://github.com/msavdert/obenhub/commit/b95de559d0655b688fc6daadb5eae4a0ed0f625d))
* **lab:** close G2, the Oracle lab is built from this repository ([#231](https://github.com/msavdert/obenhub/issues/231)) ([e32ee5c](https://github.com/msavdert/obenhub/commit/e32ee5ca0f15415ff9dca937e111ab620c05fdef))
* **lab:** F7 evidence on slice1 and F8 for lead time on a gradual approach ([#239](https://github.com/msavdert/obenhub/issues/239)) ([d328976](https://github.com/msavdert/obenhub/commit/d32897656de93b7b469224313a5575bce78de769))
* **roadmap:** tick the Stage 5 rehearsal on Aiven and Supabase ([#232](https://github.com/msavdert/obenhub/issues/232)) ([7cde33e](https://github.com/msavdert/obenhub/commit/7cde33e92fb6da330c0ff17d2880a0f684d3c42f))

## [0.22.0](https://github.com/msavdert/obenhub/compare/v0.21.0...v0.22.0) (2026-12-01)


### Features

* **lab:** build the Oracle lab from blank OL9 VMs (G2) ([#221](https://github.com/msavdert/obenhub/issues/221)) ([493e09b](https://github.com/msavdert/obenhub/commit/493e09b8d937fba9c71df2622d101e5ea78e86d4))
* **lab:** scenario run against a managed PostgreSQL service (Stage 5) ([#224](https://github.com/msavdert/obenhub/issues/224)) ([3662f1a](https://github.com/msavdert/obenhub/commit/3662f1a9d14cadf4964551598a2b737ab1516236))


### Bug fixes

* **lab:** every Oracle home resolves the shared Net files ([#228](https://github.com/msavdert/obenhub/issues/228)) ([097e122](https://github.com/msavdert/obenhub/commit/097e122896881bbef442e050570be1260d3aae20))
* **lab:** managed scenarios expect what a managed service has ([#226](https://github.com/msavdert/obenhub/issues/226)) ([facb4f4](https://github.com/msavdert/obenhub/commit/facb4f4c23f2bd95dd1ecbc8733c049698f919f5))


### Documentation

* **lab:** Aiven evidence of the managed lab complete ([#229](https://github.com/msavdert/obenhub/issues/229)) ([d1aa688](https://github.com/msavdert/obenhub/commit/d1aa688b64a564a8f738a33032d533d0df404ad2))
* **lab:** first evidence of the managed lab (Supabase 9 of 9) ([#227](https://github.com/msavdert/obenhub/issues/227)) ([1deb927](https://github.com/msavdert/obenhub/commit/1deb927ae35d4ea254376a2d0e3e3f54a63df86d))
* **roadmap:** F7 alert lead time before client impact ([#220](https://github.com/msavdert/obenhub/issues/220)) ([03492c2](https://github.com/msavdert/obenhub/commit/03492c232c6a7bbb41378890b4fb79b11edb9fa0))
* **roadmap:** Stage 5 free part and Managed Oracle are current work ([#223](https://github.com/msavdert/obenhub/issues/223)) ([027573f](https://github.com/msavdert/obenhub/commit/027573f6ac688abdb61926f4a528899357407ed6))

## [0.21.0](https://github.com/msavdert/obenhub/compare/v0.20.0...v0.21.0) (2026-11-30)


### Features

* **packs:** alert on a crash-looping container on Kubernetes (F3c) ([#202](https://github.com/msavdert/obenhub/issues/202)) ([775b662](https://github.com/msavdert/obenhub/commit/775b662403b9fa54a6a0bcfde8c7cfabdc561b4a))
* **packs:** alert on an OOM kill from the kernel log (F3b) ([#201](https://github.com/msavdert/obenhub/issues/201)) ([adb6bc7](https://github.com/msavdert/obenhub/commit/adb6bc71e3b9d110890567727456d635defb594d))
* **packs:** alert on lock table saturation and invalid indexes (F5c) ([#206](https://github.com/msavdert/obenhub/issues/206)) ([a08712a](https://github.com/msavdert/obenhub/commit/a08712a20d7e8a3b041427a772c20d46d8742cbd))

## [0.20.0](https://github.com/msavdert/obenhub/compare/v0.19.0...v0.20.0) (2026-11-29)


### Features

* **deploy:** test the VM guide page with a host-binary Collector (G1b) ([909010f](https://github.com/msavdert/obenhub/commit/909010fb1babbb44c4c96a7204295462ff395f3a))
* **deploy:** test the VM guide page with a host-binary Collector (G1b) ([#184](https://github.com/msavdert/obenhub/issues/184)) ([909010f](https://github.com/msavdert/obenhub/commit/909010fb1babbb44c4c96a7204295462ff395f3a))
* **lab:** ship db.server.top_query from the slice1 primary per ADR 0009 ([#174](https://github.com/msavdert/obenhub/issues/174)) ([2edce7c](https://github.com/msavdert/obenhub/commit/2edce7cd5b14640edb338bd0fe541a656f424a1c))
* **packs:** add a 5 m slow tier with the autovacuum backlog per ADR 0009 ([#171](https://github.com/msavdert/obenhub/issues/171)) ([4016ccd](https://github.com/msavdert/obenhub/commit/4016ccd6ad6f806b229aa80d60656c221d79ec0b))
* **packs:** alert on a replication slot's time to loss (F5a) ([#190](https://github.com/msavdert/obenhub/issues/190)) ([83782bf](https://github.com/msavdert/obenhub/commit/83782bf50986068767ec17373262975af6b5868b))
* **packs:** alert on a saturated disk queue, not on busy time (F3a) ([#193](https://github.com/msavdert/obenhub/issues/193)) ([8b8aa66](https://github.com/msavdert/obenhub/commit/8b8aa662a8bd647e82fb5b657b1047b06bfc11f2))
* **packs:** alert on a sequence near the end of its owning column's range (F5b) ([#197](https://github.com/msavdert/obenhub/issues/197)) ([e03ee2d](https://github.com/msavdert/obenhub/commit/e03ee2dd6a153948039f16e0578bfeca597433ae))
* **packs:** alert on server log entries with a second vmalert per lab (F2) ([#198](https://github.com/msavdert/obenhub/issues/198)) ([bcbd739](https://github.com/msavdert/obenhub/commit/bcbd739626ef5f4486af4d3ba8a2f25a3b518167))
* **packs:** read pg_stat_statements totals and wait events per ADR 0009 ([#170](https://github.com/msavdert/obenhub/issues/170)) ([67baf17](https://github.com/msavdert/obenhub/commit/67baf17d741042ab0ba5c8b6c5f73cf6f36b61a8))
* **packs:** show the Oracle alert-log entries with an ORA- code on the dashboard ([#191](https://github.com/msavdert/obenhub/issues/191)) ([87c45f0](https://github.com/msavdert/obenhub/commit/87c45f0bcd63efb524a16a8c34402558a1349079))


### Bug fixes

* **deploy:** keep the container page's secrets owner-only ([#188](https://github.com/msavdert/obenhub/issues/188)) ([8c4d55b](https://github.com/msavdert/obenhub/commit/8c4d55bebd8013e3d02182e9646afc45d0e7a252))
* **lab:** wait for the slow tier to settle after slice1's outage scenarios ([#192](https://github.com/msavdert/obenhub/issues/192)) ([a5db3fa](https://github.com/msavdert/obenhub/commit/a5db3fa59e7cb9e4b6d6871eb3e51ef67f3618df))
* **packs:** keep tables vacuumed in the last three naptimes out of PostgresAutovacuumBacklog ([#172](https://github.com/msavdert/obenhub/issues/172)) ([c8f22bd](https://github.com/msavdert/obenhub/commit/c8f22bdccc9ec658e9379a6088fae3f9ff131806))
* **scripts:** count a targeted suite after a rule change when it ran control ([#194](https://github.com/msavdert/obenhub/issues/194)) ([e7dc6e9](https://github.com/msavdert/obenhub/commit/e7dc6e90eeca23be39c3e8b46d5788e0a25a9dc1))


### Performance

* **packs:** one guarded pg_stat_statements statement with a cheaper guard (F6) ([#185](https://github.com/msavdert/obenhub/issues/185)) ([46de3df](https://github.com/msavdert/obenhub/commit/46de3dffd7b00e2e05d0703ac311b9109b14b794))
* **packs:** read pg_stat_activity once per scrape (F4) ([#176](https://github.com/msavdert/obenhub/issues/176)) ([055170b](https://github.com/msavdert/obenhub/commit/055170bd97c05b25b5f6235e5e693c51f2ccaa60))


### Documentation

* **adr:** add ADR 0009 on query-level and relation-scaled cardinality ([#168](https://github.com/msavdert/obenhub/issues/168)) ([a9fe101](https://github.com/msavdert/obenhub/commit/a9fe1011bc68e925f525a33383fc2538c5bbe43b))
* **guides:** monitor an Oracle database obenhub did not build (G3) ([#186](https://github.com/msavdert/obenhub/issues/186)) ([12d00d0](https://github.com/msavdert/obenhub/commit/12d00d050afecccd43f76fe38d21c0451f1ac3ee))
* **guides:** monitor PostgreSQL on Kubernetes, a StatefulSet or CloudNativePG (G1c) ([#187](https://github.com/msavdert/obenhub/issues/187)) ([63e619c](https://github.com/msavdert/obenhub/commit/63e619cb02227a3ddf1b9d6907d1bd7ac4bb95f1))
* **guides:** monitor PostgreSQL run by a cloud provider, tested on Supabase and Aiven (G1d) ([#196](https://github.com/msavdert/obenhub/issues/196)) ([304364d](https://github.com/msavdert/obenhub/commit/304364d8d7c353ddb5b785c8cdf6e0ccc48d945b))
* **guides:** split the install guide into "Monitor what you already run" (G1a) ([#183](https://github.com/msavdert/obenhub/issues/183)) ([71da319](https://github.com/msavdert/obenhub/commit/71da319b03572e1ee60cc8273b9731f5ed9b8cc3))
* **lab:** record the F4 overhead remeasurement with the current pack ([#181](https://github.com/msavdert/obenhub/issues/181)) ([e4b0f93](https://github.com/msavdert/obenhub/commit/e4b0f934b1940589136aa136193219d3ceb62bad))
* **roadmap:** add F6, a cheaper guard for the pg_stat_statements queries ([#182](https://github.com/msavdert/obenhub/issues/182)) ([1f7637a](https://github.com/msavdert/obenhub/commit/1f7637a4d44e15f3e057e20b716ad3798dbebed1))
* **roadmap:** add phase G, monitoring a database obenhub did not build ([#178](https://github.com/msavdert/obenhub/issues/178)) ([335cffd](https://github.com/msavdert/obenhub/commit/335cffd971f0ce102aabddcba6112f6bf2ea225c))
* **roadmap:** F2 done; disk I/O, slot and sequence parts of F3 and F5 done ([#200](https://github.com/msavdert/obenhub/issues/200)) ([cf82da5](https://github.com/msavdert/obenhub/commit/cf82da5970fe16879a413cf091fca7c0ffe9ca3c))
* **roadmap:** G3 done; G1 waits only for the managed-service page ([#189](https://github.com/msavdert/obenhub/issues/189)) ([7670e10](https://github.com/msavdert/obenhub/commit/7670e108991597bdfcd53b0722a933891c522192))
* **roadmap:** run phase G before F2, F3 and F5 ([#179](https://github.com/msavdert/obenhub/issues/179)) ([57e6b96](https://github.com/msavdert/obenhub/commit/57e6b96d15d49893f28a2800bb72137ec486ad53))

## [0.19.0](https://github.com/msavdert/obenhub/compare/v0.18.0...v0.19.0) (2026-11-24)


### ⚠ BREAKING CHANGES

* **slice1:** run the slice1 lab on postgresql 19 ([#166](https://github.com/msavdert/obenhub/issues/166))

### Features

* **oracle:** check the oracledb receiver against CDB26 ([#165](https://github.com/msavdert/obenhub/issues/165)) ([0ab2dee](https://github.com/msavdert/obenhub/commit/0ab2dee92ae536640ae74b111d68d6e494fa8561))
* **packs:** read the subscription counters on postgresql 15 to 19 ([#164](https://github.com/msavdert/obenhub/issues/164)) ([3be64fe](https://github.com/msavdert/obenhub/commit/3be64fe0b6969449945fa043168aa35191ca8ff2))
* **packs:** run the oracle pack SQL on 19c release updates and 26ai ([#163](https://github.com/msavdert/obenhub/issues/163)) ([98ad710](https://github.com/msavdert/obenhub/commit/98ad71076c8d7def38af918721c22fc801c70911))
* **packs:** run the postgresql pack SQL on every supported major ([#160](https://github.com/msavdert/obenhub/issues/160)) ([2d1ed72](https://github.com/msavdert/obenhub/commit/2d1ed723c598a17bec09fbaeab604ce176b14a6d))
* **slice1:** run the slice1 lab on postgresql 19 ([#166](https://github.com/msavdert/obenhub/issues/166)) ([562a6a1](https://github.com/msavdert/obenhub/commit/562a6a1bbd02f447d9d6db187ec1b018117995a3))


### Documentation

* **lab:** evidence for slice1, stage3, k8s and pgha after [#160](https://github.com/msavdert/obenhub/issues/160) ([#161](https://github.com/msavdert/obenhub/issues/161)) ([8751110](https://github.com/msavdert/obenhub/commit/8751110bc7bd9607454b70c25eef80a61415d563))
* **roadmap:** C2 done after the pgha rebuild ([#158](https://github.com/msavdert/obenhub/issues/158)) ([8907785](https://github.com/msavdert/obenhub/commit/890778509a1792d86ed7de9210fcfd4a92e048fd))
* **roadmap:** tick E2, E3 and E4 with the suites of 2026-11-24 ([#167](https://github.com/msavdert/obenhub/issues/167)) ([dce28ca](https://github.com/msavdert/obenhub/commit/dce28caed3cdada631810aa31393cc18247d9f1f))

## [0.18.0](https://github.com/msavdert/obenhub/compare/v0.17.0...v0.18.0) (2026-11-23)


### Features

* **deploy:** compose backend and gateway, host Collector and Helm values outside the lab (D1) ([#140](https://github.com/msavdert/obenhub/issues/140)) ([bd8e686](https://github.com/msavdert/obenhub/commit/bd8e686cdaa43a333c49261824cbf029a417f6b1))
* **lab:** inventories generated from a per-lab target list (C7) ([#137](https://github.com/msavdert/obenhub/issues/137)) ([6625ec0](https://github.com/msavdert/obenhub/commit/6625ec0b80fa115cb20b5e4ced5fb96f603df28f))
* **lab:** map changes to the scenarios they can affect (A2) ([#119](https://github.com/msavdert/obenhub/issues/119)) ([77cc952](https://github.com/msavdert/obenhub/commit/77cc952473d88674a48fafa745282aed1db5add2))
* **lab:** pgha and oracle read their addresses from untracked files (D4) ([#143](https://github.com/msavdert/obenhub/issues/143)) ([2eabe0c](https://github.com/msavdert/obenhub/commit/2eabe0c73ecbc3ea4a35c1a5f6066d1c49fc8d49))
* **packs:** collection interval stated per pack, CollectionIntervalTooLong rules (C5) ([#134](https://github.com/msavdert/obenhub/issues/134)) ([51a1742](https://github.com/msavdert/obenhub/commit/51a1742a0faca43648dbd4cc432b349c5437bef2))
* **packs:** description and runbook_url on every alert, runbooks for scenario-fired alerts (C6) ([#135](https://github.com/msavdert/obenhub/issues/135)) ([872e511](https://github.com/msavdert/obenhub/commit/872e51136df5e8fca21d46cc6d997883d0ec01e3))
* **packs:** one Collector fragment per pack, checked against the labs by lint:otelcol (C7) ([#138](https://github.com/msavdert/obenhub/issues/138)) ([f9fc8b6](https://github.com/msavdert/obenhub/commit/f9fc8b6274325d921f00f63e0f317d9caa8e9c93))
* **packs:** production threshold defaults with per-lab override series (C4) ([#139](https://github.com/msavdert/obenhub/issues/139)) ([3584feb](https://github.com/msavdert/obenhub/commit/3584feb6bf2d836e4041b67285372a0192767930))


### Bug fixes

* **k8s:** up.sh waits for the CNPG webhook and a healthy Cluster ([#153](https://github.com/msavdert/obenhub/issues/153)) ([8037e39](https://github.com/msavdert/obenhub/commit/8037e39edb8d63a0a4188afd4f1fd79df5562645))
* **k8s:** worker-stopped waits for its allowed PostgresSeriesVanished ([#156](https://github.com/msavdert/obenhub/issues/156)) ([4510722](https://github.com/msavdert/obenhub/commit/4510722d81f1b00c1a25c1eacbdc4a7246b46d49))
* **lab:** evidence check counts later failures and requires control last ([#118](https://github.com/msavdert/obenhub/issues/118)) ([181471c](https://github.com/msavdert/obenhub/commit/181471c598c0bb2d0987e12e6d240b9ac9441543))
* **lab:** harness checks running images, covers gaps between scenarios, proves the sinks (B3) ([#128](https://github.com/msavdert/obenhub/issues/128)) ([3bbd2be](https://github.com/msavdert/obenhub/commit/3bbd2bed36398498c9bd9a29afad289f746e8ac5))
* **lab:** name the node in KubernetesNodeNotReady; collect database app (B2) ([#126](https://github.com/msavdert/obenhub/issues/126)) ([e57f30f](https://github.com/msavdert/obenhub/commit/e57f30fda724cc9847907c586d3cc3cfeb8200fa))
* **lab:** slice1 uses the shared Alertmanager config without inhibit rules (B4) ([#127](https://github.com/msavdert/obenhub/issues/127)) ([b225a60](https://github.com/msavdert/obenhub/commit/b225a609cd78e62974ced20d1ee1ce2538a5cbce))
* **mon:** victoriametrics-metrics-datasource back to 1.0.1 ([#146](https://github.com/msavdert/obenhub/issues/146)) ([4f6f8a9](https://github.com/msavdert/obenhub/commit/4f6f8a914b5d5c1c9f2f04f03518b9a8e4b13c0a))
* **oracle:** fsfo-failover allows OracleBackupFailed of the promoted standby ([#147](https://github.com/msavdert/obenhub/issues/147)) ([e7a36bd](https://github.com/msavdert/obenhub/commit/e7a36bdfd1216bbc509e9fc7547c3d60410de301))
* **oracle:** primary-changed ignores demotions; backup kinds, gateway, pools (B1) ([#123](https://github.com/msavdert/obenhub/issues/123)) ([4ac9423](https://github.com/msavdert/obenhub/commit/4ac942364c8441eb1264b6d141fe2a53d6b1cb61))
* **oracle:** processes-exhausted keeps the instance exhausted while the fault is held ([#148](https://github.com/msavdert/obenhub/issues/148)) ([c0e174e](https://github.com/msavdert/obenhub/commit/c0e174e37fa6ba8cbd12ec6af4c1a7c3a7e04eab))
* **renovate:** hold back kind and kubectl minors by package name (A4) ([#121](https://github.com/msavdert/obenhub/issues/121)) ([bfa6ee9](https://github.com/msavdert/obenhub/commit/bfa6ee9a2d7ac52784a6a6dd5f7dbe6b6a9bfe0b))
* **scripts:** harness self-tests do not ask for lab suites ([#155](https://github.com/msavdert/obenhub/issues/155)) ([531d74c](https://github.com/msavdert/obenhub/commit/531d74c3280dc94a8fed9dc6cef8f5e385dc0486))


### Documentation

* **adr:** ADR 0005 amendment, a pack holds a Collector fragment (C7) ([#136](https://github.com/msavdert/obenhub/issues/136)) ([887e63d](https://github.com/msavdert/obenhub/commit/887e63d3347f4521978361398a9071259485c2e1))
* **adr:** ADR 0006 amendment, target identity is cluster plus instance (C3) ([#132](https://github.com/msavdert/obenhub/issues/132)) ([86654c6](https://github.com/msavdert/obenhub/commit/86654c6db971ef5ff18e99e51b6620e98db60f55))
* fix documents that drifted and check the site navigation (A3) ([#120](https://github.com/msavdert/obenhub/issues/120)) ([6b20ea1](https://github.com/msavdert/obenhub/commit/6b20ea1a77b52fb30625091ee939c2fd34fb5c9f))
* **guides:** quick start on slice1 and install guide, timed on a clean VM (D3) ([#144](https://github.com/msavdert/obenhub/issues/144)) ([f2cda71](https://github.com/msavdert/obenhub/commit/f2cda7177b393e7f7f95748e809262d23b79a587))
* **lab:** evidence of the B and C chain of 2026-11-22 ([#149](https://github.com/msavdert/obenhub/issues/149)) ([b32cdb7](https://github.com/msavdert/obenhub/commit/b32cdb7e7877db3a63bf466820f5591991b22757))
* **lab:** k8s evidence after [#153](https://github.com/msavdert/obenhub/issues/153) and [#156](https://github.com/msavdert/obenhub/issues/156) ([#157](https://github.com/msavdert/obenhub/issues/157)) ([ceb1370](https://github.com/msavdert/obenhub/commit/ceb1370b44ef2ec79c5bfbb9b1efa85e33063e33))
* **lab:** pgha evidence after the C2 wipe and rebuild ([#154](https://github.com/msavdert/obenhub/issues/154)) ([4a37df6](https://github.com/msavdert/obenhub/commit/4a37df6a3b568f364e63a312cd8b4ae7d14ae20f))
* **lab:** record the oracle suite after B1 ([#124](https://github.com/msavdert/obenhub/issues/124)) ([cd8c2fc](https://github.com/msavdert/obenhub/commit/cd8c2fc9524b28602bdb7587f8959a224362adb4))
* **oracle:** lab evidence for the oracledbreceiver role refresh fix ([#142](https://github.com/msavdert/obenhub/issues/142)) ([af2d886](https://github.com/msavdert/obenhub/commit/af2d886a05ed7e23b046f8ca606106760363204a))
* **roadmap:** order after the 0.17.0 review, packs out of the lab first ([#116](https://github.com/msavdert/obenhub/issues/116)) ([93257fc](https://github.com/msavdert/obenhub/commit/93257fcbdde9169e3280c50edb2c5dc7efa1fbab))
* **roadmap:** place the ideas from the dasha review in C5, F1 and F5 ([#125](https://github.com/msavdert/obenhub/issues/125)) ([c4edb40](https://github.com/msavdert/obenhub/commit/c4edb4086e10fb4508ba158e4c78ac00e9fd8d4d))

## [0.17.0](https://github.com/msavdert/obenhub/compare/v0.16.1...v0.17.0) (2026-11-19)


### Features

* **lab:** pgBackRest page checksum alert and backup-checksum-error scenario in slice1 ([#108](https://github.com/msavdert/obenhub/issues/108)) ([c4aea14](https://github.com/msavdert/obenhub/commit/c4aea14fffffe8378bed401761095edc64ae89c3))
* **scripts:** tiered lab evidence, affected scenarios per change and a full suite before a release ([#110](https://github.com/msavdert/obenhub/issues/110)) ([8ed2eaa](https://github.com/msavdert/obenhub/commit/8ed2eaaad08257e630367ea21f821ea026cfde18))


### Bug fixes

* **lab:** per-lab etcd disk latency thresholds over the upstream defaults ([#113](https://github.com/msavdert/obenhub/issues/113)) ([e47dc14](https://github.com/msavdert/obenhub/commit/e47dc1442cb2f501c8f29e1a1acfdb483cdd84ee))
* **lab:** slot-invalidated waits for checkpoint headroom after pausing the backups ([#111](https://github.com/msavdert/obenhub/issues/111)) ([095fdc1](https://github.com/msavdert/obenhub/commit/095fdc1e32ab3e2e879e720b8eeb6709fd50558a))


### Documentation

* **lab:** record the full five-lab suite chain before release 0.17.0 ([#115](https://github.com/msavdert/obenhub/issues/115)) ([1443560](https://github.com/msavdert/obenhub/commit/14435604352143a5eb816395912a4607d61dfa6d))
* **lab:** record the slice1 backup-stage suite and close the backup roadmap items ([#112](https://github.com/msavdert/obenhub/issues/112)) ([37e22f2](https://github.com/msavdert/obenhub/commit/37e22f2a47410d9d823f5dadb2d1035da9efd9d7))
* **roadmap:** usable outside the lab, after PostgreSQL 19 ([#114](https://github.com/msavdert/obenhub/issues/114)) ([020cffc](https://github.com/msavdert/obenhub/commit/020cffc47848422aa6c7168065354daf37f231ef))

## [0.16.1](https://github.com/msavdert/obenhub/compare/v0.16.0...v0.16.1) (2026-11-17)


### Bug fixes

* **lab:** pgha provision restarts etcd and PostgreSQL on a version-only change ([#102](https://github.com/msavdert/obenhub/issues/102)) ([d12e45d](https://github.com/msavdert/obenhub/commit/d12e45d5e627bce1ef31a7d26e69b16872954b2f))
* **lab:** slot-invalidated issues a second CHECKPOINT when the first leaves the slot unreserved ([#104](https://github.com/msavdert/obenhub/issues/104)) ([0215a43](https://github.com/msavdert/obenhub/commit/0215a43c65e9d72a1d5e4cb9bc63fcb59d51ab7e))
* **lab:** stage3 client load at 20 tps so its fsyncs do not trip EtcdHighCommitDurations ([#105](https://github.com/msavdert/obenhub/issues/105)) ([0748a86](https://github.com/msavdert/obenhub/commit/0748a86793cc17f520fa013fa8809468de442396))


### Documentation

* **lab:** record the update-wave suite chain and close the roadmap item ([#107](https://github.com/msavdert/obenhub/issues/107)) ([1b3339e](https://github.com/msavdert/obenhub/commit/1b3339efdb6bd60e15eaed0133a4fa6833e0e9c9))
* **roadmap:** homelab as a long-running target, after the stages close ([#106](https://github.com/msavdert/obenhub/issues/106)) ([d32156d](https://github.com/msavdert/obenhub/commit/d32156d13319a9723af9dc6988e6fc6dc7267eae))

## [0.16.0](https://github.com/msavdert/obenhub/compare/v0.15.0...v0.16.0) (2026-11-16)


### Features

* **lab:** Oracle backup-failed and backup-stale scenarios (ADR 0008 decision 8) ([#81](https://github.com/msavdert/obenhub/issues/81)) ([b3bc7f1](https://github.com/msavdert/obenhub/commit/b3bc7f112c3ff95cf17bce858095c1dc80633145))
* **lab:** Oracle dashboard panels for the password-expired and archiver-stuck signals ([#87](https://github.com/msavdert/obenhub/issues/87)) ([396a67f](https://github.com/msavdert/obenhub/commit/396a67fca4f1e04951bffb0068bfb97a73c8fd9d))
* **lab:** Oracle fsfo-failover scenario, open-mode gate on primary-count rules (ADR 0008 decision 8) ([#84](https://github.com/msavdert/obenhub/issues/84)) ([36d7054](https://github.com/msavdert/obenhub/commit/36d7054ccd73c87a22cd76ffe2f4fe4532846afd))
* **lab:** slice1 dashboard panels for xid age, idle transactions, locks, deadlocks, checkpoints and a slot-retaining-wal scenario ([#88](https://github.com/msavdert/obenhub/issues/88)) ([ecbc813](https://github.com/msavdert/obenhub/commit/ecbc813a6a8ce0ad95a0ee5c5f41c181b76910df))


### Bug fixes

* **lab:** Oracle fsfo-failover allows OracleBackupStale for the promoted standby ([#90](https://github.com/msavdert/obenhub/issues/90)) ([971f256](https://github.com/msavdert/obenhub/commit/971f2565d96ac9833f97ae47a2881d22693cd7c8))
* **lab:** Oracle restore-roles restores missing archived logs when reinstatement fails (ORA-38761) ([#89](https://github.com/msavdert/obenhub/issues/89)) ([8b89246](https://github.com/msavdert/obenhub/commit/8b892462bd54ad4bff9c34d155ae830a9b93ef02))


### Documentation

* close the Oracle first slice (ADR 0008) ([#92](https://github.com/msavdert/obenhub/issues/92)) ([c308d7c](https://github.com/msavdert/obenhub/commit/c308d7c2196020fc2df753f95f5223227e677387))

## [0.15.0](https://github.com/msavdert/obenhub/compare/v0.14.0...v0.15.0) (2026-11-15)


### Features

* **lab:** alert rules for the Oracle Data Guard pack ([#63](https://github.com/msavdert/obenhub/issues/63)) ([b44cb75](https://github.com/msavdert/obenhub/commit/b44cb75844d679234844c3f6b4a09850082cf78a))
* **lab:** Collector on every Oracle VM with host metrics, journald and alert logs ([#67](https://github.com/msavdert/obenhub/issues/67)) ([1a20159](https://github.com/msavdert/obenhub/commit/1a20159a542e8b1bd7e916741cf54b2a55d68c17))
* **lab:** Collector on ora-dg-obs and the oracledb role-staleness record ([#61](https://github.com/msavdert/obenhub/issues/61)) ([ea721e2](https://github.com/msavdert/obenhub/commit/ea721e26c80517c6ce3be57512645ec891e74ba5))
* **lab:** first Oracle fault scenarios on the CDB19 Data Guard pair ([#64](https://github.com/msavdert/obenhub/issues/64)) ([421c06b](https://github.com/msavdert/obenhub/commit/421c06b161ebe39c5276f96696bd4a34a6a7c55f))
* **lab:** Oracle archiver-stuck scenario, local archive destinations in the DG pack (ADR 0008 decision 8) ([#79](https://github.com/msavdert/obenhub/issues/79)) ([5a2f653](https://github.com/msavdert/obenhub/commit/5a2f6535ef7fd85c77164d0c7d38d43a347823b2))
* **lab:** Oracle blocking-session scenario and lock wait alert (ADR 0008 decision 8) ([#77](https://github.com/msavdert/obenhub/issues/77)) ([660e5c8](https://github.com/msavdert/obenhub/commit/660e5c8f18a2d785496b86571cc9bd76d655bb24))
* **lab:** Oracle Data Guard dashboard ([#65](https://github.com/msavdert/obenhub/issues/65)) ([285b034](https://github.com/msavdert/obenhub/commit/285b0343d0776d9ed12352daed62fa99d2def020))
* **lab:** Oracle first slice - monitoring users, Collector config and Data Guard pack ([#58](https://github.com/msavdert/obenhub/issues/58)) ([4527b28](https://github.com/msavdert/obenhub/commit/4527b28a876cd123be8f34ae61f23c6f0aac2688))
* **lab:** Oracle listener probe with tcp_check (ADR 0008 decision 7) ([#69](https://github.com/msavdert/obenhub/issues/69)) ([147f481](https://github.com/msavdert/obenhub/commit/147f481abc7dee7bc691be671bb18f14c53198a7))
* **lab:** Oracle listener-stopped scenario (ADR 0008 decision 8) ([#70](https://github.com/msavdert/obenhub/issues/70)) ([a66dbe3](https://github.com/msavdert/obenhub/commit/a66dbe37dd383bd5192192fe81e4b494cd2a9f17))
* **lab:** Oracle monitoring backend with a shared mutual-TLS gateway ([#60](https://github.com/msavdert/obenhub/issues/60)) ([c250baa](https://github.com/msavdert/obenhub/commit/c250baae83bce302b0154bd8d077a2ff2f3c4e19))
* **lab:** Oracle password-expired scenario and monitoring account alert (ADR 0008 decision 8) ([#71](https://github.com/msavdert/obenhub/issues/71)) ([09ab75d](https://github.com/msavdert/obenhub/commit/09ab75da2dfc7df158b3c174d883211c516b9861))
* **lab:** Oracle processes-exhausted scenario and saturation alert (ADR 0008 decision 8) ([#73](https://github.com/msavdert/obenhub/issues/73)) ([78c9b41](https://github.com/msavdert/obenhub/commit/78c9b41c4ba5ed5eca59d9acbba58c4bfcd3421e))
* **lab:** Oracle tablespace-full scenario and tablespace usage alert (ADR 0008 decision 8) ([#75](https://github.com/msavdert/obenhub/issues/75)) ([fd79f33](https://github.com/msavdert/obenhub/commit/fd79f33eb8562d35be19f9213e1105d43ba992e0))
* **lab:** pg_basebackup comparison scenario in slice1 ([#54](https://github.com/msavdert/obenhub/issues/54)) ([1172594](https://github.com/msavdert/obenhub/commit/1172594d242168a75d4bbade550d8c8062f8f125))
* **lab:** pgBackRest in slice1 with backup alerts, stale and PITR scenarios ([#51](https://github.com/msavdert/obenhub/issues/51)) ([b9bea94](https://github.com/msavdert/obenhub/commit/b9bea942a0edababead5ac5d3379fe7084c37ce6))
* **lab:** RMAN backups and backup monitoring for the CDB19 Data Guard pair ([#68](https://github.com/msavdert/obenhub/issues/68)) ([e8e8518](https://github.com/msavdert/obenhub/commit/e8e8518b9abd4876da57a3f1411d34d4359cc2ad))


### Documentation

* **adr:** 0008 Oracle lab scope, topology and first slice ([#55](https://github.com/msavdert/obenhub/issues/55)) ([192789d](https://github.com/msavdert/obenhub/commit/192789d57a0e7c7ed0d430698d7dc6d422c76699))
* recheck Oracle receiver facts, add managed Oracle and operator items ([#59](https://github.com/msavdert/obenhub/issues/59)) ([08aaa8e](https://github.com/msavdert/obenhub/commit/08aaa8e234e4b575069fcd097f8db41b93412b19))
* **roadmap:** run Oracle in parallel with the PostgreSQL items ([#53](https://github.com/msavdert/obenhub/issues/53)) ([846bf5c](https://github.com/msavdert/obenhub/commit/846bf5c23bff163076738ddd7ab7d93439c4bebe))
* **roadmap:** track upstream issue contrib[#53105](https://github.com/msavdert/obenhub/issues/53105) and the oracledb role candidate ([#57](https://github.com/msavdert/obenhub/issues/57)) ([fd41361](https://github.com/msavdert/obenhub/commit/fd41361c9651e833a3c876c51e29d1ec4bae05c9))
* **roadmap:** version drift item for every engine ([#56](https://github.com/msavdert/obenhub/issues/56)) ([d0202f5](https://github.com/msavdert/obenhub/commit/d0202f57e071c302863507c3717060a51bf6d5f6))

## [0.14.0](https://github.com/msavdert/obenhub/compare/v0.13.0...v0.14.0) (2026-11-13)


### ⚠ BREAKING CHANGES

* **lab:** metric, attribute and alert names change per ADR 0006; restart running lab Collectors and recreate vmalert/Alertmanager before the next suite.

### refactor

* **lab:** apply the naming contract (ADR 0006) ([#26](https://github.com/msavdert/obenhub/issues/26)) ([bcbb5e2](https://github.com/msavdert/obenhub/commit/bcbb5e264da02c120de81e407a35dc450b8c8d25))


### Features

* **lab:** add CloudNativePG/Kubernetes and host dashboards ([#29](https://github.com/msavdert/obenhub/issues/29)) ([f1a233f](https://github.com/msavdert/obenhub/commit/f1a233f84a412c8098863f5020d550e5c77aa8f8))
* **lab:** add the pgha synchronous-standby-cut scenario and a missing-sync-standby alert ([#34](https://github.com/msavdert/obenhub/issues/34)) ([239409f](https://github.com/msavdert/obenhub/commit/239409f6d172904d2476f9e071504e0e95a40be9))
* **lab:** add the stage 4 kind lab with CloudNativePG and a PostgreSQL 18 cluster ([b1fabeb](https://github.com/msavdert/obenhub/commit/b1fabeb37bb3c42eef20a504d1ce8e2b1d332a4d))
* **lab:** alert on CloudNativePG primary changes and run switchover and failover scenarios on kind ([9cf57f5](https://github.com/msavdert/obenhub/commit/9cf57f5f707150424b73d5266c077ae454c31966))
* **lab:** alert on fenced CloudNativePG instances and slots retaining WAL, with fenced, replica-cut and slot scenarios on kind ([427ccbf](https://github.com/msavdert/obenhub/commit/427ccbfc46c055d1109d1709e47bfcd0410a20fa))
* **lab:** alert on NotReady Kubernetes nodes and run a worker power-cut scenario on kind ([362c2bd](https://github.com/msavdert/obenhub/commit/362c2bd983a4fff2481c794bd7e979064c8f2c52))
* **lab:** alert on two writable primaries from Patroni and from PostgreSQL ([#22](https://github.com/msavdert/obenhub/issues/22)) ([87e8dfc](https://github.com/msavdert/obenhub/commit/87e8dfcb51e9dc233756985075c44b07b5a851ed))
* **lab:** archive WAL in slice1, monitor pg_stat_archiver, add archiver-failing ([#31](https://github.com/msavdert/obenhub/issues/31)) ([84e2472](https://github.com/msavdert/obenhub/commit/84e247249f7d1b33ca261db3ff2428328b71aec8))
* **lab:** collect PostgreSQL, Kubernetes and logs from the kind lab into obenhub-k8s ([5237de8](https://github.com/msavdert/obenhub/commit/5237de84bcf2ff51e3a544593af90c15d7cb1dda))
* **lab:** report labs whose suite evidence predates their code ([#24](https://github.com/msavdert/obenhub/issues/24)) ([e92dba5](https://github.com/msavdert/obenhub/commit/e92dba5b93213eb657d4a6bfc9afdd7229d575dd))
* **lab:** run scenario suites on a clean tree under one host lock ([#23](https://github.com/msavdert/obenhub/issues/23)) ([dbe9b53](https://github.com/msavdert/obenhub/commit/dbe9b530ab820f32c98c2a07f1cf19f480051748))
* **lab:** scrape CloudNativePG's exporter for cnpg_collector_* only ([f7cf626](https://github.com/msavdert/obenhub/commit/f7cf626649bafa3149699cc87afd6440a3380f29))


### Bug fixes

* **ci:** open the end-of-life issue only on a finding ([#47](https://github.com/msavdert/obenhub/issues/47)) ([3f6ba85](https://github.com/msavdert/obenhub/commit/3f6ba85538f6232165456944cedcc633257723fa))
* **lab:** count only complete, clean suites of the full scenario list on main ([#28](https://github.com/msavdert/obenhub/issues/28)) ([025ed9f](https://github.com/msavdert/obenhub/commit/025ed9f957aa44b2d970665cfd309f90d7fd1c5c))
* **lab:** guard temp-dir removal, fail on silent timeouts, move the suite lock to the user runtime dir ([#42](https://github.com/msavdert/obenhub/issues/42)) ([09e96f3](https://github.com/msavdert/obenhub/commit/09e96f31c0635a76b3b151656dc8ea3b76f84790))
* **lab:** keep prose out of the evidence staleness check and reject suites with mixed or missing config hashes ([#41](https://github.com/msavdert/obenhub/issues/41)) ([2a87758](https://github.com/msavdert/obenhub/commit/2a87758ff6c24b0c5aa53477f8cc024c95472a1d))
* **lab:** pgha provision waits for a healthy cluster, load runs as app, images by digest ([#35](https://github.com/msavdert/obenhub/issues/35)) ([4e1c22d](https://github.com/msavdert/obenhub/commit/4e1c22dfcd2df34c54dfd867365a719820f389a4))
* **lab:** pin images by digest, keep passwords off command lines, wait for conditions instead of sleeps ([#33](https://github.com/msavdert/obenhub/issues/33)) ([f9f76c2](https://github.com/msavdert/obenhub/commit/f9f76c22ea52089e45f3e24d49bc6e1c372a0301))
* **lab:** run every pack rule test file, fix the archiver backlog pending case ([#32](https://github.com/msavdert/obenhub/issues/32)) ([64b90d1](https://github.com/msavdert/obenhub/commit/64b90d12f7bea5f0b34a1f8d0e7a0f91c1152947))
* **lab:** start slot-invalidated only well before the next timed checkpoint ([#45](https://github.com/msavdert/obenhub/issues/45)) ([aba0f39](https://github.com/msavdert/obenhub/commit/aba0f395cd27cbb500ba650bc3ec5831fb37b918))
* **lab:** tie PostgresSeriesVanished to the pack queries, alert on a held xmin horizon, give the split-brain alerts a scrape of margin ([#43](https://github.com/msavdert/obenhub/issues/43)) ([276ffee](https://github.com/msavdert/obenhub/commit/276ffee1d878b3468d9677e8fb86670c9bb55959))
* **lab:** wait for Patroni to name a Sync Standby before cutting it ([#38](https://github.com/msavdert/obenhub/issues/38)) ([2d9245b](https://github.com/msavdert/obenhub/commit/2d9245b0c7808117775652e9e7d79658a8a3c49e))
* **lab:** widen the snapshot scope, fix slot retention on standbys, monitor app in slice1 ([#30](https://github.com/msavdert/obenhub/issues/30)) ([03183d1](https://github.com/msavdert/obenhub/commit/03183d19fedcdcc6dc7b6c7245278e5747173caf))


### Performance

* **lab:** measure Collector overhead with the current pack and a CPU-saturated arm ([#37](https://github.com/msavdert/obenhub/issues/37)) ([1be1361](https://github.com/msavdert/obenhub/commit/1be13616bcf4f20e1cc996a881b97b25ecbe5b19))


### Documentation

* **adr:** choose pgBackRest with a pg_basebackup comparison, plan PostgreSQL 19 next to 18 ([#48](https://github.com/msavdert/obenhub/issues/48)) ([5818981](https://github.com/msavdert/obenhub/commit/58189812aa98948015dffe3ab5f6344def3344cb))
* **adr:** record Collector topology, scraped endpoints, packs and MetricsQL ([#20](https://github.com/msavdert/obenhub/issues/20)) ([1a14d7f](https://github.com/msavdert/obenhub/commit/1a14d7ff4ddfaf7c880b15f0c6201e72c79c7902))
* correct stale lab and roadmap text, record the next steps and the accepted gaps ([#40](https://github.com/msavdert/obenhub/issues/40)) ([c12e353](https://github.com/msavdert/obenhub/commit/c12e3536c77f59b912b86d6187f2e33da8d908b2))
* every change through a PR, releases only at milestones ([#19](https://github.com/msavdert/obenhub/issues/19)) ([820e4a1](https://github.com/msavdert/obenhub/commit/820e4a14d537031f129cce513edec602bd31f02e))
* reduce the roadmap to open items and record the hardening pass ([#25](https://github.com/msavdert/obenhub/issues/25)) ([7952167](https://github.com/msavdert/obenhub/commit/7952167f42dd09fbc3eac9e14374d98ae941dd9d))
* replace "nothing runs yet" with a lab status list ([#18](https://github.com/msavdert/obenhub/issues/18)) ([e2adf20](https://github.com/msavdert/obenhub/commit/e2adf2002a597bb13318336c5dc3d1cb437eee4d))
* **roadmap:** plan stage 4, CloudNativePG on kind ([716c1fb](https://github.com/msavdert/obenhub/commit/716c1fb08f7851208148c9b4318d436b5992538d))
* **roadmap:** tick the stage 4 Collector item ([0d2d0e4](https://github.com/msavdert/obenhub/commit/0d2d0e4f5d1428d68238a155bbd078b17f6e3d33))
* **roadmap:** tick the stage 4 kind lab item ([604d8d5](https://github.com/msavdert/obenhub/commit/604d8d5d926c7627421b072646ae8a207f5a6f63))

## [0.13.0](https://github.com/msavdert/obenhub/compare/v0.12.0...v0.13.0) (2026-11-11)


### Features

* **lab:** add a host pack with filesystem and memory alerts and their pgha fault scenarios ([7e01fae](https://github.com/msavdert/obenhub/commit/7e01faec554701b557a6a18961e24d728f2129bd))
* **lab:** add network partition scenarios and a HostRebooted alert on pgha ([43ce10d](https://github.com/msavdert/obenhub/commit/43ce10d4a04fcbda8fda67b92768cdbaa666aafc))
* **lab:** add the pgha leader-killed scenario (Patroni frozen, watchdog reset) ([76a86ba](https://github.com/msavdert/obenhub/commit/76a86bad57823ed30171a59021cdafe9736a7f32))

## [0.12.0](https://github.com/msavdert/obenhub/compare/v0.11.0...v0.12.0) (2026-11-10)


### Features

* **lab:** carry the stage 3 fault scenarios over to the pgha VMs ([13a02f5](https://github.com/msavdert/obenhub/commit/13a02f520660aa5857498bafc6e23348d30f9f89))

## [0.11.0](https://github.com/msavdert/obenhub/compare/v0.10.0...v0.11.0) (2026-11-10)


### Features

* **lab:** add the slot-invalidated scenario and move ReplicationSlotInvalidated to the PostgreSQL pack ([c251158](https://github.com/msavdert/obenhub/commit/c251158889cd571ffc92115bd83dc6cd4125fdc2))

## [0.10.0](https://github.com/msavdert/obenhub/compare/v0.9.0...v0.10.0) (2026-11-10)


### Features

* **lab:** make CollectorAbsent per Collector ([9cf6e60](https://github.com/msavdert/obenhub/commit/9cf6e60cc4cfbb4f4ed2f9e4524f571f9edbf160))

## [0.9.0](https://github.com/msavdert/obenhub/compare/v0.8.0...v0.9.0) (2026-11-09)


### Features

* **lab:** per-node Collectors and an mTLS gateway backend for the pgha VMs ([8c8bd3f](https://github.com/msavdert/obenhub/commit/8c8bd3f625981b9538f2e5f48d9c04ccd37c7db2))

## [0.8.0](https://github.com/msavdert/obenhub/compare/v0.7.0...v0.8.0) (2026-11-09)


### Features

* **lab:** etcd, PostgreSQL 18 and Patroni with TLS on three Debian VMs ([8730c38](https://github.com/msavdert/obenhub/commit/8730c381f2ee9a1a83949d2ed0a857dca40a7524))


### Bug fixes

* **lab:** reload alerting config before each stage 3 scenario ([e1575a3](https://github.com/msavdert/obenhub/commit/e1575a37a178eb1b3ade014484a8579f7ddbb92c))

## [0.7.0](https://github.com/msavdert/obenhub/compare/v0.6.0...v0.7.0) (2026-11-09)


### Features

* **lab:** PgBouncer pool, client-limit and wait-time alerts ([a4361d9](https://github.com/msavdert/obenhub/commit/a4361d91eb721277827c6980378301bbb0b1f07c))

## [0.6.0](https://github.com/msavdert/obenhub/compare/v0.5.0...v0.6.0) (2026-11-08)


### Features

* **lab:** PostgreSQL health signals and two-tier capacity alerts ([52aa86e](https://github.com/msavdert/obenhub/commit/52aa86ee6a4cddc81e600fcceec7314b9807d3d1))


### Documentation

* **roadmap:** plan stage 5 as one short session per cloud provider ([ed9cc18](https://github.com/msavdert/obenhub/commit/ed9cc189b6089f64fbb5ea6e19765821a3ec257f))

## [0.5.0](https://github.com/msavdert/obenhub/compare/v0.4.0...v0.5.0) (2026-11-08)


### Features

* **lab:** monitor etcd and Patroni failsafe in the stage 3 lab ([3c91995](https://github.com/msavdert/obenhub/commit/3c919952f055dc15931996ad819f3d5131ccb5d4))

## [0.4.0](https://github.com/msavdert/obenhub/compare/v0.3.0...v0.4.0) (2026-11-07)


### Features

* **lab:** add the stage 3 Patroni lab ([8a666d5](https://github.com/msavdert/obenhub/commit/8a666d52f0c53ef93139d66569f66f01887c73d6))
* **lab:** measure OBI v1.0.0 against PostgreSQL and PgBouncer ([8d7de00](https://github.com/msavdert/obenhub/commit/8d7de00537af9a8255caf27ba7c06b426780c060))

## [0.3.0](https://github.com/msavdert/obenhub/compare/v0.2.0...v0.3.0) (2026-11-07)


### Features

* **lab:** monitor logical replication in the stage 2 lab ([856ac8d](https://github.com/msavdert/obenhub/commit/856ac8ded45cb2d925f110ee3c0349811a7c928a))
* **lab:** monitor PgBouncer in the stage 2 lab ([fcdf4cc](https://github.com/msavdert/obenhub/commit/fcdf4ccd77051a19db677eeaf11155fbba9d7ea2))


### Documentation

* **roadmap:** plan one OBI experiment after the PgBouncer step ([e65960e](https://github.com/msavdert/obenhub/commit/e65960e3fdb105216a50b7237d2fadc50aa02373))

## [0.2.0](https://github.com/msavdert/obenhub/compare/v0.1.0...v0.2.0) (2026-11-07)


### Features

* **lab:** fault scenarios, no-fault control and Grafana dashboard for slice 1 ([8531b09](https://github.com/msavdert/obenhub/commit/8531b094982fef7a7eaebcf32c9a867ba1b6c219))
* **lab:** first slice lab with PostgreSQL 18, Collector, Victoria stack and alerting ([00656c1](https://github.com/msavdert/obenhub/commit/00656c1153deeeff4944e8761598e86d87b0200a))
* **lab:** measure Collector overhead on pg-lab; keep passwords out of pg_stat_statements ([39f9fee](https://github.com/msavdert/obenhub/commit/39f9fee7a0515fbd8dc845feb1e219d406858caa))


### Documentation

* **adr:** narrow the first slice after an external review ([525cad9](https://github.com/msavdert/obenhub/commit/525cad9fb8644da9bf93ff0987c6b38e53eed6dc))

## 0.1.0 (2026-11-06)


### Bug fixes

* **release:** start the first release at 0.1.0 ([ee1d493](https://github.com/msavdert/obenhub/commit/ee1d493231051b9dcf8762208a83a6a438798933))


### Documentation

* record goal, architecture, receiver strategy and licence decisions ([faeef70](https://github.com/msavdert/obenhub/commit/faeef7056c4e47df756733d53aaff9420de68260))
