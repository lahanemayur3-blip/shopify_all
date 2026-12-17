@AccessControl.authorizationCheck: #NOT_REQUIRED
@EndUserText.label: 'Shopify Order - Projection View'
@Metadata.allowExtensions: true
define root view entity ZC_SHOPIFY_ORDER
  provider contract transactional_query
  as projection on ZI_SHOPIFY_ORDER
{
  key Uuid,
  ShopifyOrderId,
  CreatedAt,
  CancelReason,
  CancelledAt,
  UpdatedDate,
  UpdatedTime,
  ConfirmationNumber,
  current_total_price,
  CurrentSubtotalPrice,
  CurrentTotalDiscounts,
  CurrentTotalTax,
  OrderNumber,
  Tags,
  TaxLineTitle,
  TotalLineItemsPrice,
  TotalShippingAmount,
  BillingAddress1,
  BillingPhone,
  BillingCity,
  BillingZip,
  BillingName,
  BillingCountryCode,
  BillingProvinceCode,
  CustomerEmail,
  CustomerPhone,
  CustDefAddress1,
  CustDefCity,
  CustDefZip,
  CustDefPhone,
  CustDefName,
  CustDefProvinceCode,
  CustDefCountryCode,
  LineItemId,
  LineItemQuantity,
  LineItemFulfillableQty,
  ProductId,
  Sku,
  ShippingAddress1,
  ShippingPhone,
  ShippingCity,
  ShippingZip,
  ShippingName,
  ShippingCountryCode,
  ShippingProvinceCode,
      final_status,
      location_id,  
  SalesOrder,
  SoStatus,
  SoMessage,
  method
//    @Consumption.valueHelpDefinition: [{
//    entity: { name: 'ZI_SHOPIFY_ACTION_VH', element: 'ActionCode' } }]
//  @Consumption.filter: { selectionType: #SINGLE, multipleSelections: false,
//                         mandatory: true, defaultValue: 'CREATE' }
//  @ObjectModel.text.element: [ 'ActionText' ]
//  @UI.textArrangement: #TEXT_ONLY
//  ActionCategory,
//  ActionText
} 
