@AccessControl.authorizationCheck: #NOT_REQUIRED
@EndUserText.label: 'Shopify order header - projection'
@Metadata.allowExtensions: true
define root view entity ZC_SHOPIFY_HDR_MAPPING
  provider contract transactional_query
  as projection on ZI_SHOPIFY_HDR_MAPPING
  
 
{
  key ShopifyOrderId,
  key Method,
  key UpdatedDate,
  key UpdatedTime,
      CreatedAt,
      CancelReason,
      CancelledAt,
      ConfirmationNumber,
      CurrentTotalPrice,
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
      ShippingAddress1,
      ShippingPhone,
      ShippingCity,
      ShippingZip,
      ShippingName,
      ShippingCountryCode,
      ShippingProvinceCode,
      FinalStatus,
      SalesOrder,
      SoStatus,
      SoMessage,
      SalesOrganization,
      DistributionChannel,
      Division,
      SoldToParty,
      SalesOrderType,
      ReturnOrderType,
      BaseSalesOrder,
      /* Associations */
      _Item : redirected to composition child ZC_SHOPIFY_ITEM_MAPPING

}
