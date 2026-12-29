-- Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
-- SPDX-License-Identifier: Apache-2.0
-- Run against stopped 0.0.19. Only job, attempt and obligation IDs leave
-- the database. A pending receipt can also be one of the conflicting owners.
BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;
WITH pending AS (
  SELECT id, args->'receipt' AS receipt FROM oban_jobs
  WHERE state IN ('available','scheduled','executing','retryable')
    AND worker IN ('Mondek.RoutedNotificationWorker','Mondek.NotificationCaseProbe')
    AND args ? 'receipt'
), incomplete AS (
  SELECT p.id FROM pending p
  JOIN notification_envelope_members m ON m.envelope_id=(p.receipt->>'group')::uuid
  JOIN attempts a ON a.id=m.attempt_id JOIN occurrences o ON o.id=a.occurrence_id
  WHERE p.receipt ? 'group'
  GROUP BY p.id
  HAVING count(*) NOT BETWEEN 2 AND 100 OR min(m.position)<>0 OR max(m.position)<>count(*)-1
    OR count(DISTINCT m.digest)<>1 OR bool_or(m.leader_job_id IS DISTINCT FROM p.id)
    OR bool_or(jsonb_typeof(o.projection->'body') IS DISTINCT FROM 'object')
    OR count(DISTINCT (o.monitoring_incident_id IS NULL))<>1
), receipts AS (
  SELECT id, (receipt->>'attempt')::uuid AS attempt_id FROM pending WHERE receipt ? 'attempt'
  UNION ALL
  SELECT p.id, m.attempt_id FROM pending p LEFT JOIN notification_envelope_members m
    ON m.envelope_id=(p.receipt->>'group')::uuid WHERE p.receipt ? 'group'
), active AS (
  (SELECT DISTINCT ON (a.occurrence_id) a.id FROM attempts a
   JOIN occurrences o ON o.id=a.occurrence_id
   WHERE o.status='delivering' AND a.status='started' AND o.monitoring_incident_id IS NULL
   ORDER BY a.occurrence_id,a.started_at DESC,a.id)
  UNION SELECT attempt_id FROM receipts
), admissions AS (
  SELECT o.obligation_id, a.id FROM active JOIN attempts a USING(id)
  JOIN occurrences o ON o.id=a.occurrence_id
  WHERE a.status='started' AND o.monitoring_incident_id IS NULL
), reservations AS (
  SELECT o.obligation_id, r.epoch, r.occurrence_id FROM correlation_reservations r
  JOIN occurrences o ON o.id=r.occurrence_id
  WHERE r.status='reserved' AND o.monitoring_incident_id IS NULL
), owners AS (
  SELECT obligation_id FROM admissions UNION ALL SELECT obligation_id FROM reservations
)
SELECT CASE WHEN a.id IS NULL THEN 'missing receipt evidence' ELSE 'pending receipt' END AS finding,
       r.id AS job_id, r.attempt_id, o.obligation_id
FROM receipts r LEFT JOIN attempts a ON a.id=r.attempt_id LEFT JOIN occurrences o ON o.id=a.occurrence_id
UNION ALL
SELECT 'incomplete group evidence', id, NULL, NULL FROM incomplete
UNION ALL
SELECT 'conflicting claims', NULL, NULL, obligation_id FROM owners GROUP BY obligation_id HAVING count(*)>1
UNION ALL
SELECT 'invalid reservation credit', NULL, NULL, r.obligation_id
FROM reservations r LEFT JOIN correlation_credits c ON c.occurrence_id=r.occurrence_id
WHERE c.epoch IS DISTINCT FROM r.epoch OR c.spent>=c."limit"
UNION ALL
SELECT 'invalid attempt credit', NULL, a.id, a.obligation_id
FROM admissions a JOIN notification_obligations n ON n.id=a.obligation_id
JOIN occurrences o ON o.obligation_id=a.obligation_id
LEFT JOIN correlation_credits c ON c.occurrence_id=o.id
GROUP BY a.id, a.obligation_id, n.legacy_uncredited
HAVING count(c.epoch)>1 OR (count(c.epoch)=0 AND NOT n.legacy_uncredited)
ORDER BY 1,2,3,4;
COMMIT;
