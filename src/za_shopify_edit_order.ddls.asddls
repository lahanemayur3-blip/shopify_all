@EndUserText.label: 'Edit Shopify order - action parameter'
define root abstract entity ZA_SHOPIFY_EDIT_ORDER
{
  ShopifyOrderId : abap.char(20);     // order_edit.order_id
  EditId         : abap.char(20);     // order_edit.id - duplicate webhook protection (optional)
  _Items         : composition [0..*] of ZA_SHOPIFY_EDIT_ITEM;
}
