@EndUserText.label: 'Shopify Action Value Help'
@ObjectModel.resultSet.sizeCategory: #XS
define view entity ZI_SHOPIFY_ACTION_VH
  as select from DDCDS_CUSTOMER_DOMAIN_VALUE_T( p_domain_name: 'ZD_SHOPIFY_ACTION' ) as Dom

{
      @UI.hidden: true
  key Dom.domain_name,
      @UI.hidden: true
  key Dom.value_position,
      @UI.hidden: true
      @Semantics.language: true
  key Dom.language,
      @EndUserText.label: 'Action'
      @ObjectModel.text.element: [ 'Description' ]
      @UI.textArrangement: #TEXT_ONLY
      Dom.value_low as ActionCode,
      @Semantics.text: true
      @UI.hidden: true
      Dom.text      as Description


}
where
  Dom.language = $session.system_language
