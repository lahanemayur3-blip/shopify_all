@AccessControl.authorizationCheck: #NOT_REQUIRED
@EndUserText.label: 'Shopify order item - projection'
@Metadata.allowExtensions: true
define view entity ZC_SHOPIFY_ITEM_MAPPING
  as projection on ZI_SHOPIFY_ITEM_MAPPING
{
  key Uuid,
      ShopifyOrderId,
      Method,
      UpdatedDate,
      UpdatedTime,
      LineItemId,
      LineItemQuantity,
      LineItemFulfillableQty,
      CurrentTotalPrice,
      CurrentTotalDiscounts,
      ProductId,
      Sku,
      LocationId,
      Product,
      Plant,
      /* Associations */
      _Header : redirected to parent ZC_SHOPIFY_HDR_MAPPING
}
