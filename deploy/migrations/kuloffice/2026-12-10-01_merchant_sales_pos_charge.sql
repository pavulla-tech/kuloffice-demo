-- The POS checkout (KulOffice docs/merchants/pos-checkout-e-fecho-do-dia.md):
-- a sale keeps the reference of whoever asked for it (the operator's, or the
-- sender's of a charge sent to the POS), printed on the receipt, and the
-- charge it came from.
ALTER TABLE merchant_sales ADD COLUMN IF NOT EXISTS merchant_reference varchar(40) NOT NULL DEFAULT '';
ALTER TABLE merchant_sales ADD COLUMN IF NOT EXISTS pos_charge_id varchar(40) NOT NULL DEFAULT '';
CREATE INDEX IF NOT EXISTS idx_merchant_sales_pos_charge_id ON merchant_sales (pos_charge_id);
