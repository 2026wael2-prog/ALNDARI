-- =============================================================================
-- Wave 89: Enforce Below-Cost Sale Ban at Database Level
-- Blocks any sales invoice item (invoices.type = 'sale', status <> 'void')
-- whose net unit price in base currency (SAR) is below products.cost_price
-- (with 0.01 SAR FX rounding tolerance). Never blocks purchases, returns, or voids.
-- =============================================================================

CREATE OR REPLACE FUNCTION public.fn_guard_sale_below_cost_price()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_inv_type      text;
  v_inv_status    text;
  v_inv_currency  text;
  v_inv_rate      numeric;
  v_cost_price    numeric;
  v_product_name  text;
  v_net_unit_doc  numeric;
  v_net_unit_base numeric;
BEGIN
  IF NEW.product_id IS NULL OR COALESCE(NEW.quantity, 0) <= 0 THEN
    RETURN NEW;
  END IF;

  SELECT i.type, i.status, COALESCE(i.currency_code, 'SAR'), COALESCE(i.exchange_rate, 1)
  INTO v_inv_type, v_inv_status, v_inv_currency, v_inv_rate
  FROM public.invoices i
  WHERE i.id = NEW.invoice_id;

  -- Strictly apply ONLY to active sales invoices (never purchases, returns, or voids)
  IF v_inv_type IS DISTINCT FROM 'sale' OR v_inv_status = 'void' THEN
    RETURN NEW;
  END IF;

  SELECT COALESCE(p.cost_price, 0), COALESCE(p.name_ar, 'صنف غير محدد')
  INTO v_cost_price, v_product_name
  FROM public.products p
  WHERE p.id = NEW.product_id;

  IF COALESCE(v_cost_price, 0) <= 0 THEN
    RETURN NEW;
  END IF;

  v_net_unit_doc := GREATEST(0, COALESCE(NEW.unit_price, 0) - (COALESCE(NEW.discount_amount, 0) / NEW.quantity));
  v_net_unit_base := CASE
    WHEN upper(v_inv_currency) = 'SAR' THEN v_net_unit_doc
    ELSE public.fn_to_base_amount(v_inv_currency, v_net_unit_doc, v_inv_rate, 'SAR')
  END;

  IF v_net_unit_base + 0.01 < v_cost_price THEN
    RAISE EXCEPTION 'يُمنع البيع بأقل من سعر الشراء للمنتج "%" — صافي سعر البيع (% ر.س) أقل من سعر الشراء (% ر.س)',
      v_product_name, ROUND(v_net_unit_base, 2), ROUND(v_cost_price, 2)
      USING ERRCODE = 'P0001';
  END IF;

  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS trg_guard_sale_below_cost_price ON public.invoice_items;

CREATE TRIGGER trg_guard_sale_below_cost_price
  BEFORE INSERT OR UPDATE OF unit_price, discount_amount, quantity, product_id
  ON public.invoice_items
  FOR EACH ROW
  EXECUTE FUNCTION public.fn_guard_sale_below_cost_price();
