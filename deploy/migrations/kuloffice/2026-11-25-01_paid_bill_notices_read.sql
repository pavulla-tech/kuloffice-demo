-- A bill's notices to its payer are read once the bill has ended (KulOffice
-- internal/gatewaybill settleNotices). Bills that ended before that change are
-- not read from the Gateway again, so their notices are settled here.
UPDATE customer_notices n SET read_at = now()
FROM gateway_bills b
WHERE n.read_at IS NULL AND n.product = 'bills' AND n.subject = b.id
  AND n.account_id = b.payer_account_id
  AND b.status IN ('rejected', 'paid', 'cancelled', 'expired', 'closed_unpaid');
