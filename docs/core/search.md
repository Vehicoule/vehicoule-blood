# Federated search

The [coordinator](../../app/search.blood) accepts one batch of canonical items per provider. Give each coordinator a fresh session ID. Begin a query with providers in priority order and the desired result limit. A duplicate provider rejects the request without replacing the current search.

Use `plan_search` with verified search capabilities and the requested medium, then `begin_plan`. Lower numeric priorities come first. Ties retain input order. Disabled and unsupported providers are skipped. The coordinator filters returned items by both requested and declared media before counting distinct results.

Use snapshot to display the available items and each provider's pending, timed out, failed or successful status. An earlier provider can displace provisional results, so retain selection by item identity. Use results for a settled response. A failed provider and a successful empty response are distinct. A cancelled or superseded request cannot publish a snapshot.

When a provider misses its deadline, call `expire(request, provider)` with the original request token. The first terminal callback wins. Expiry preserves other providers’ results and is distinct from cancelling the whole query. The host owns the timer and cancellation of outstanding I/O.

The limit applies to distinct items after merging. Each provider retains at most that many distinct items. The host supplies the query, applies capability filters, resolves provider identities, enforces deadlines, reports failures and cancels outstanding I/O. Pagination and error detail remain open. See [order and cancellation tests](../../app/search_tests.blood).
