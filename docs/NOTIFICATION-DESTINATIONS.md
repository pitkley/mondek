# Named notification destinations

Use a private JSON file to send the same notifications to one or more named SMTP and webhook receivers. All active destinations serve one audience. Choose receivers whose users can see the same incident evidence. Other listed destinations can finish their own work, including a closure owed long after the previous attempt. Adding an inactive receiver does not send anything to it.

Existing [SMTP](EMAIL-NOTIFICATIONS.md) and [webhook](WEBHOOK-NOTIFICATIONS.md) installations can keep their current settings. The file is optional until first activation. Plan the switch before adopting it because subsequent enabled restarts require a valid file.

## Configure the controller

1. Stop the previous controller and drain its workers. Use one controller with the same PostgreSQL database through the switch. Back up the database and keep the previous private configuration.
2. Place the file outside the repository. Mount it read-only into the controller. Make it readable by the controller user with mode `0600` or `0400`. For group read, use `0640` or `0440` and set `MONDEK_NOTIFICATION_CONFIG_GROUP_ID` to the file's numeric group inside the container. The controller checks the opened regular file and accepts up to 65,536 bytes.
3. Remove nonempty `MONDEK_SMTP_*` and `MONDEK_WEBHOOK_*` settings, including legacy port and transport defaults. Set `MONDEK_NOTIFICATION_CONFIG_FILE` to the mounted path. Set `MONDEK_NOTIFICATION_ADAPTER=file` in Compose to override its default SMTP selection. In a direct controller environment the file path alone selects file mode.
4. Start the controller and verify `/health`. Check the notification inventory for held work or approaching expiry. A restart reads the file again. Editing the mounted file alone does not change delivery.

For example, after replacing the example addresses, this file selects email and retains a webhook for prior work.

```json
{
  "revision": 1,
  "active": ["oncall-mail"],
  "destinations": [
    {
      "id": "oncall-mail",
      "label": "On-call email",
      "type": "smtp",
      "host": "relay.example.invalid",
      "port": 587,
      "transport": "starttls",
      "from": "monitor@example.invalid",
      "to": "oncall@example.invalid"
    },
    {
      "id": "operations",
      "label": "Operations webhook",
      "type": "webhook",
      "url": "https://example.invalid/hooks/operations",
      "timeout_ms": 10000
    }
  ]
}
```

Use 1–16 distinct entries, including inactive ones. Each needs an ID of 1–64 ASCII letters, digits, hyphens or underscores and a nonblank label of at most 128 characters. List one or more distinct configured IDs in `active`. Order has no effect. Duplicate JSON keys, unknown fields, duplicate mailboxes and equivalent webhook addresses are rejected. Keep URLs, headers and credentials private.

- SMTP requires `host`, `from` and `to`. Supply one bare address for each mailbox. The defaults are port 25 and `plain`. Use `starttls` or `tls` for authenticated delivery and supply both `username` and `password`. See [email notifications](EMAIL-NOTIFICATIONS.md).
- Webhooks require an HTTPS URL, with HTTP allowed for loopback testing. Optional fields are `headers`, `template` and `cacertfile`. File paths resolve relative to the JSON file. See [webhook notifications](WEBHOOK-NOTIFICATIONS.md) for header restrictions and templates.
- Both transports accept `timeout_ms` from 1,000 through 30,000, defaulting to 10,000.

## Test and enable a second receiver

1. Keep the existing receiver active and add the new one as inactive. Increase the revision and restart. In **Notifications → Destination tests**, inspect the running revision and the active and inactive IDs. **Validate file** checks the mounted file against activation rules without changing routing or contacting receivers. Validation cannot verify connectivity. To check a proposed edit on a file-configured controller, mount the edited file and validate before restarting.
2. Select **Send test** beside the new ID and confirm. This makes one real request using the running settings for that destination, even if the file has since changed. Expect a **Mondek test** email or a synthetic webhook with no incident evidence. Webhook templates must preserve the test marker in a JSON value. A test can trigger downstream automation. Check the receiver before retrying an uncertain result.
3. Review **Recent tests**. Operators share the same history. Mondek shows the latest ten admissions and retains up to 1,000 with actor, destination ID, time and outcome. An interrupted send can remain unconfirmed. Tests have no automatic retries and consume no incident attempts. While paused you can validate but cannot send. Allow ten seconds between tests across the installation and one minute per destination.
4. To send new alerts to both receivers, set `"active": ["oncall-mail", "operations"]` and increase the revision again. Validate and restart. Each receiver has its own queue, attempt budget and delivery history. Adding a receiver does not replay old alerts. Removing an ID from the active list leaves it available for outstanding work if it remains in the file.

## Diagnose partial delivery

Open a notification from the list, incident or result. **Delivery across destinations** shows the intended receivers for that event. A retry, split or replacement does not add another receiver. A destination counts as delivered once all required pieces have been accepted. Prior coverage counts toward the intended total and is shown separately. Skipped receivers were owed no message and are excluded from that total. For example, **1 of 1 delivered · 1 skipped** means the only receiver owed a recovery accepted it. For example, **1 of 3 delivered · 1 covered · 1 retrying** means only one receiver has accepted new delivery and one still needs work. Earlier records with unknown intent omit the ratio.

List summaries read acceptance and delivery state in bulk. They check pause, receiver availability, incident acknowledgements and case reservations directly. Other holds, such as a new maintenance window, can take until the scheduler rechecks the message to appear. Open the notification for a fresh evaluation of all delivery conditions. This timing affects the displayed status only. The worker always checks eligibility before sending.

Expand a receiver to see the action, remaining attempts, timing and recent attempts. A paused installation needs delivery resumed. A blocked receiver needs its original settings restored before the deadline. An expired message will not resume. A failed or interrupted attempt may still have reached the receiver, so a later recovery can go there even if the original message expired. Acknowledging an incident does not confirm delivery.

The [HTTP API](API-ROUTES.md) includes `delivery_events` on notification rows. `GET /api/v1/notifications/{id}` expands each event into destinations with up to eight recent messages per destination and five attempts per message. Check `more_messages` and `more_attempts` for truncated history. The event totals use all required messages.

## Revisions and ownership

Start with a positive integer revision. Increase it when changing IDs, receiver addresses, transport type or active selection. To select the webhook in the example, set `active` to `["operations"]` and increase `revision` to 2. Existing messages keep their original destination. A lower revision or changed routing under the same revision fails enabled startup. To roll back, restore the previous content with a higher revision, such as 3.

Keep the same revision for a label edit, header or credential rotation, relay change with the same mailbox, timeout change or reordering. The database tracks the file revision, selected IDs, endpoint fingerprints and retained mailbox ownership. The private file remains the source of connection settings.

- Preserve existing webhook IDs and exact URLs during adoption. The ID and URL fingerprint jointly identify the destination. Changing a token in the URL changes identity. To drain an old endpoint, keep its original entry inactive and give the replacement a different ID.
- Include each exact historical email recipient you still intend to reach. File mode never sends unlisted mail through another relay. Old mail binds by mailbox. New mail also records the permanent ID. Keep that ID while the mailbox has retained ownership, including after removal and re-addition. An assignment conflict names the original ID.
- Removing an entry revokes delivery. Frozen work waits for the matching transport until its existing [transport expiry](UPGRADING.md#notification-scheduling). It cannot move to a replacement. A raw developer HTTP target has no file identity and cannot be adopted this way.

## Pause, recovery and handover

Set `MONDEK_NOTIFICATION_ADAPTER=off` and restart to [pause delivery](RUNNERS-AND-NOTIFICATIONS.md#turn-delivery-off). Resume with `file` and restart. Neither change requires a revision bump. A valid file lets the controller recognize restored destinations while paused. If the file is absent or invalid during a pause, the controller retains the last accepted routing revision, reports the problem and continues monitoring without using legacy transports. Restore the accepted file or a higher revision before resuming.

Each activation advances a database generation, including a restart with unchanged routing. A superseded controller returns HTTP 503 for health and observation uploads. The runner retries original evidence subject to spool limits. A generation mismatch does not consume delivery credit or start an expiry timer. A send already admitted may finish. The superseded controller pauses its own Oban queues when it detects the handover. A database notification prompts that check, with a one-second recheck in case the signal is missed. A database outage alone does not trigger a pause. Avoid overlapping controllers and stop old workers before changing settings. For a software downgrade follow the [upgrade and restore procedure](UPGRADING.md#notification-queue-handover).
