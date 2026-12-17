@AccessControl.authorizationCheck: #NOT_REQUIRED
@EndUserText.label: 'Shopify order item with SAP mapping'
@Metadata.ignorePropagatedAnnotations: true
define view entity ZI_SHOPIFY_ITEM_MAPPING
  as select from zshopify_order as shop

  // Child -> parent: the line belongs to the header with the same order id + message
  association to parent ZI_SHOPIFY_HDR_MAPPING as _Header
    on  $projection.ShopifyOrderId = _Header.ShopifyOrderId
    and $projection.Method         = _Header.Method
    and $projection.UpdatedDate    = _Header.UpdatedDate
    and $projection.UpdatedTime    = _Header.UpdatedTime

  association [0..1] to zdb_matl_map  as _MatlMap  on  _MatlMap.channel       = 'SHOPIFY'
                                                   and _MatlMap.channel_matnr = shop.sku

  association [0..1] to zdb_plant_map as _PlantMap on  _PlantMap.channel    = 'SHOPIFY'
                                                   and _PlantMap.plant_code = shop.location_id
{
  key shop.uuid                      as Uuid,
      shop.id                        as ShopifyOrderId,
      shop.method                    as Method,
      shop.updated_date              as UpdatedDate,
      shop.updated_time              as UpdatedTime,
      shop.line_item_id              as LineItemId,
      shop.line_item_quantity        as LineItemQuantity,
      shop.line_item_fulfillable_qty as LineItemFulfillableQty,
      shop.current_total_price       as CurrentTotalPrice,      // -> ZSEL
      shop.current_total_discounts   as CurrentTotalDiscounts,  // -> ZDIS
      shop.product_id                as ProductId,
      shop.sku                       as Sku,
      shop.location_id               as LocationId,

      // Derived SAP values
      _MatlMap.sap_matnr             as Product,
      '1000' as plant,
//      _PlantMap.sap_plant            as Plant,   // <-- adjust to the real SAP-plant column

      /* Associations */
      _Header
}
