@AccessControl.authorizationCheck: #NOT_REQUIRED 

@EndUserText.label: 'Shopify order - SAP sales order reference' 

define view entity ZI_SHOPIFY_SO_REF 

  as select from zshopify_order 

{ 

  key id               as ShopifyOrderId, 

      max(sales_order) as SalesOrder 

} 

where method    = 'CreateOrder' 

  and so_status = 'S' 

group by id 
