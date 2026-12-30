@EndUserText.label: 'Edit Shopify order - item'
define abstract entity ZA_SHOPIFY_EDIT_ITEM
{
  LineItemId : abap.char(20);       // Shopify line item id (order_edit format)
  Delta      : abap.int4;           // change: + added, - removed (order_edit format)
  Sku        : abap.char(50);       // needed for a NEW line, or in the old format
  Quantity   : abap.int4;           // old format only: new total quantity, 0 = remove
  Price      : abap.dec(15,2);      // optional -> ZSEL on a new SO item
  Discount   : abap.dec(15,2);      // optional -> ZDIS on a new SO item
  _Order     : association to parent ZA_SHOPIFY_EDIT_ORDER;
}
