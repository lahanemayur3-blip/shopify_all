@EndUserText.label: 'Edit Shopify order - action parameter'
define root abstract entity ZA_SHOPIFY_EDIT_ORDER
{
  
ShopifyOrderId : abap.char(20);       // with or without leading zeros
  
_Items         : composition [0..*] of ZA_SHOPIFY_EDIT_ITEM;
}
