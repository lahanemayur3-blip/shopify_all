// Helper view: one row per Shopify order message (id + method + updated_date + updated_time)
// with the FIRST line item id of that message. Only key fields are grouped, so no LOB/string
// column ends up in GROUP BY. The root view joins back to that one line to read the header fields.
@AccessControl.authorizationCheck: #NOT_REQUIRED
@EndUserText.label: 'Shopify order - header keys'
define view entity ZI_SHOPIFY_ORD_HDR_GRP
  as select from zshopify_order
{
  key id                as ShopifyOrderId,
  key method            as Method,
  key updated_date      as UpdatedDate,
  key updated_time      as UpdatedTime,
      min(line_item_id) as FirstLineItemId
}
group by
  id,
  method,
  updated_date,
  updated_time
