" =====================================================================================
" ZBP_I_SHOPIFY_ORDER - Local Types (complete). Replace the whole tab with this.
" This BO only RECEIVES new Shopify orders into zshopify_order (POST from CPI).
" Sales orders are created / changed / cancelled by ZI_SHOPIFY_HDR_MAPPING, not here.
" Removed (28.12): actions createSalesOrder / updateSalesOrder / cancelSalesOrder, their
" constants, set_status, lif_status, lcl_buffer and the saver lsc_zi_shopify_order.
" Kept unchanged: global authorization for create, checkMandatory, checkDuplicate, and the
" update rule (PATCH only while no sales order exists).
" =====================================================================================
CLASS lhc_shopifyorder DEFINITION INHERITING FROM cl_abap_behavior_handler.
  PRIVATE SECTION.
    METHODS get_global_authorizations FOR GLOBAL AUTHORIZATION
      IMPORTING REQUEST requested_authorizations FOR ShopifyOrder RESULT result.

    METHODS get_instance_features FOR INSTANCE FEATURES
      IMPORTING keys REQUEST requested_features FOR ShopifyOrder RESULT result.

    METHODS checkMandatory FOR VALIDATE ON SAVE
      IMPORTING keys FOR ShopifyOrder~checkMandatory.

    METHODS checkDuplicate FOR VALIDATE ON SAVE
      IMPORTING keys FOR ShopifyOrder~checkDuplicate.
ENDCLASS.

CLASS lhc_shopifyorder IMPLEMENTATION.

  METHOD get_global_authorizations.
    IF requested_authorizations-%create = if_abap_behv=>mk-on.
      result-%create = if_abap_behv=>auth-allowed.
    ENDIF.
  ENDMETHOD.

  METHOD get_instance_features.
    " update ( features : instance ): PATCH allowed only while no sales order exists
    READ ENTITIES OF zi_shopify_order IN LOCAL MODE
      ENTITY ShopifyOrder
        FIELDS ( SalesOrder )
        WITH CORRESPONDING #( keys )
      RESULT DATA(orders).

    result = VALUE #( FOR o IN orders
      ( %tky    = o-%tky
        %update = COND #( WHEN o-SalesOrder IS INITIAL
                          THEN if_abap_behv=>fc-o-enabled
                          ELSE if_abap_behv=>fc-o-disabled ) ) ).
  ENDMETHOD.

  METHOD checkMandatory.
    READ ENTITIES OF zi_shopify_order IN LOCAL MODE
      ENTITY ShopifyOrder
        FIELDS ( ShopifyOrderId Sku LineItemQuantity Method )
        WITH CORRESPONDING #( keys )
      RESULT DATA(orders).

    LOOP AT orders INTO DATA(o).
      IF o-ShopifyOrderId IS INITIAL.
        APPEND VALUE #( %tky = o-%tky ) TO failed-shopifyorder.
        APPEND VALUE #( %tky = o-%tky
                        %msg = new_message_with_text(
                                 severity = if_abap_behv_message=>severity-error
                                 text     = `Shopify Order ID is mandatory` )
                        %element-ShopifyOrderId = if_abap_behv=>mk-on )
          TO reported-shopifyorder.
      ENDIF.

      " SKU is not required for EditOrder messages
      IF o-Method <> 'EditOrder' AND o-Sku IS INITIAL.
        APPEND VALUE #( %tky = o-%tky ) TO failed-shopifyorder.
        APPEND VALUE #( %tky = o-%tky
                        %msg = new_message_with_text(
                                 severity = if_abap_behv_message=>severity-error
                                 text     = `SKU is mandatory` )
                        %element-Sku = if_abap_behv=>mk-on )
          TO reported-shopifyorder.
      ENDIF.

      " CreateOrder: quantity > 0, all other methods: quantity >= 0
      IF ( o-Method = 'CreateOrder' AND o-LineItemQuantity <= 0 ) OR o-LineItemQuantity < 0.
        APPEND VALUE #( %tky = o-%tky ) TO failed-shopifyorder.
        APPEND VALUE #( %tky = o-%tky
                        %msg = new_message_with_text(
                                 severity = if_abap_behv_message=>severity-error
                                 text     = `Quantity must be > 0 for CreateOrder and >= 0 otherwise` )
                        %element-LineItemQuantity = if_abap_behv=>mk-on )
          TO reported-shopifyorder.
      ENDIF.
    ENDLOOP.
  ENDMETHOD.

  METHOD checkDuplicate.
    READ ENTITIES OF zi_shopify_order IN LOCAL MODE
      ENTITY ShopifyOrder
        FIELDS ( ShopifyOrderId LineItemId Method UpdatedDate UpdatedTime )
        WITH CORRESPONDING #( keys )
      RESULT DATA(orders).

    LOOP AT orders INTO DATA(o).
      CHECK o-ShopifyOrderId IS NOT INITIAL.

      " 1) duplicate already stored in the database:
      "    same line of the same message (order, line item, method, updated date/time)
      SELECT SINGLE uuid
        FROM zshopify_order
        WHERE id           = @o-ShopifyOrderId
          AND line_item_id = @o-LineItemId
          AND method       = @o-Method
          AND updated_date = @o-UpdatedDate
          AND updated_time = @o-UpdatedTime
          AND uuid         <> @o-Uuid
        INTO @DATA(lv_existing).

      DATA(lv_duplicate) = xsdbool( sy-subrc = 0 ).

      " 2) duplicate inside the same request (batch / changeset)
      IF lv_duplicate = abap_false.
        LOOP AT orders TRANSPORTING NO FIELDS
             WHERE ShopifyOrderId = o-ShopifyOrderId AND LineItemId  = o-LineItemId
               AND Method         = o-Method         AND UpdatedDate = o-UpdatedDate
               AND UpdatedTime    = o-UpdatedTime    AND Uuid        < o-Uuid.   " only the later one is flagged
          lv_duplicate = abap_true.
          EXIT.
        ENDLOOP.
      ENDIF.

      IF lv_duplicate = abap_true.
        APPEND VALUE #( %tky = o-%tky ) TO failed-shopifyorder.
        APPEND VALUE #( %tky = o-%tky
                        %msg = new_message_with_text(
                                 severity = if_abap_behv_message=>severity-error
                                 text     = |Order { o-ShopifyOrderId ALPHA = OUT } with line item { o-LineItemId ALPHA = OUT } already exists for this { o-Method } message| )
                        %element-ShopifyOrderId = if_abap_behv=>mk-on
                        %element-LineItemId     = if_abap_behv=>mk-on )
          TO reported-shopifyorder.
      ENDIF.
    ENDLOOP.
  ENDMETHOD.

ENDCLASS.



***"* Status values (match criticality in your UI annotation: 1 red, 2 yellow, 3 green)
**INTERFACE lif_status.
**  CONSTANTS:
**    error   TYPE c LENGTH 1 VALUE '1',
**    pending TYPE c LENGTH 1 VALUE '2',
**    success TYPE c LENGTH 1 VALUE '3'.
**ENDINTERFACE.
**
***"* Buffer between action and saver (sales order number is only known at save time)
**CLASS lcl_buffer DEFINITION FINAL.
**  PUBLIC SECTION.
**    TYPES: BEGIN OF ty_pending,
**             uuid TYPE sysuuid_x16,
**             pid  TYPE abp_behv_pid,
**           END OF ty_pending.
**    CLASS-DATA pending TYPE STANDARD TABLE OF ty_pending WITH EMPTY KEY.
**ENDCLASS.
**
***"* ---------------------------------------------------------------
**CLASS lhc_shopifyorder DEFINITION INHERITING FROM cl_abap_behavior_handler.
**  PRIVATE SECTION.
**    CONSTANTS:
**      c_so_type    TYPE c LENGTH 4  VALUE 'OR',          " TODO: sales order type
**      c_sales_org  TYPE c LENGTH 4  VALUE '1010',        " TODO
**      c_distr_chan TYPE c LENGTH 2  VALUE '10',          " TODO
**      c_division   TYPE c LENGTH 2  VALUE '00',          " TODO
**      c_sold_to    TYPE c LENGTH 10 VALUE '0010100001',  " TODO: derive from customer/email
**      c_reject_rsn TYPE c LENGTH 2  VALUE '01'.          " TODO: rejection reason for cancel
**
**    METHODS get_global_authorizations FOR GLOBAL AUTHORIZATION
**      IMPORTING REQUEST requested_authorizations FOR ShopifyOrder RESULT result.
**
**    METHODS get_instance_features FOR INSTANCE FEATURES
**      IMPORTING keys REQUEST requested_features FOR ShopifyOrder RESULT result.
**
**    METHODS createSalesOrder FOR MODIFY
**      IMPORTING keys FOR ACTION ShopifyOrder~createSalesOrder RESULT result.
**
**    METHODS updateSalesOrder FOR MODIFY
**      IMPORTING keys FOR ACTION ShopifyOrder~updateSalesOrder RESULT result.
**
**    METHODS cancelSalesOrder FOR MODIFY
**      IMPORTING keys FOR ACTION ShopifyOrder~cancelSalesOrder RESULT result.
**
**    METHODS checkMandatory FOR VALIDATE ON SAVE
**      IMPORTING keys FOR ShopifyOrder~checkMandatory.
**
**    METHODS checkDuplicate FOR VALIDATE ON SAVE
**      IMPORTING keys FOR ShopifyOrder~checkDuplicate.
**
**    METHODS set_status
**      IMPORTING uuid   TYPE sysuuid_x16
**                status TYPE c
**                text   TYPE string.
**ENDCLASS.
**
**CLASS lhc_shopifyorder IMPLEMENTATION.
**
**  METHOD get_global_authorizations.
**    IF requested_authorizations-%create = if_abap_behv=>mk-on.
**      result-%create = if_abap_behv=>auth-allowed.
**    ENDIF.
**    IF requested_authorizations-%action-createSalesOrder = if_abap_behv=>mk-on.
**      result-%action-createSalesOrder = if_abap_behv=>auth-allowed.
**    ENDIF.
**    IF requested_authorizations-%action-updateSalesOrder = if_abap_behv=>mk-on.
**      result-%action-updateSalesOrder = if_abap_behv=>auth-allowed.
**    ENDIF.
**    IF requested_authorizations-%action-cancelSalesOrder = if_abap_behv=>mk-on.
**      result-%action-cancelSalesOrder = if_abap_behv=>auth-allowed.
**    ENDIF.
**  ENDMETHOD.
**
**  METHOD get_instance_features.
**    READ ENTITIES OF zi_shopify_order IN LOCAL MODE
**      ENTITY ShopifyOrder
**        FIELDS ( SalesOrder SoStatus )
**        WITH CORRESPONDING #( keys )
**      RESULT DATA(orders).
**
**    result = VALUE #( FOR o IN orders
**      ( %tky = o-%tky
**        %update = COND #( WHEN o-SalesOrder IS INITIAL
**                          THEN if_abap_behv=>fc-o-enabled
**                          ELSE if_abap_behv=>fc-o-disabled )
**        %action-createSalesOrder = COND #( WHEN o-SalesOrder IS INITIAL
**                                           THEN if_abap_behv=>fc-o-enabled
**                                           ELSE if_abap_behv=>fc-o-disabled )
**        %action-updateSalesOrder = COND #( WHEN o-SalesOrder IS NOT INITIAL
**                                           THEN if_abap_behv=>fc-o-enabled
**                                           ELSE if_abap_behv=>fc-o-disabled )
**        %action-cancelSalesOrder = COND #( WHEN o-SalesOrder IS NOT INITIAL
**                                           THEN if_abap_behv=>fc-o-enabled
**                                           ELSE if_abap_behv=>fc-o-disabled ) ) ).
**  ENDMETHOD.
**
**  METHOD createSalesOrder.
**    READ ENTITIES OF zi_shopify_order IN LOCAL MODE
**      ENTITY ShopifyOrder ALL FIELDS WITH CORRESPONDING #( keys )
**      RESULT DATA(orders).
**
**    LOOP AT orders INTO DATA(o).
**      IF o-SalesOrder IS NOT INITIAL.
**        APPEND VALUE #( %tky = o-%tky ) TO failed-shopifyorder.
**        APPEND VALUE #( %tky = o-%tky
**                        %msg = new_message_with_text(
**                                 severity = if_abap_behv_message=>severity-error
**                                 text     = |Sales order { o-SalesOrder } already exists| )
**                      ) TO reported-shopifyorder.
**        CONTINUE.
**      ENDIF.
**
**      DATA(lv_cid) = |SO_{ sy-tabix }|.
**
**      MODIFY ENTITIES OF i_salesordertp
**        ENTITY SalesOrder
**          CREATE FIELDS ( SalesOrderType SalesOrganization DistributionChannel
**                          OrganizationDivision SoldToParty PurchaseOrderByCustomer )
**          WITH VALUE #( ( %cid                    = lv_cid
**                          SalesOrderType          = c_so_type
**                          SalesOrganization       = c_sales_org
**                          DistributionChannel     = c_distr_chan
**                          OrganizationDivision    = c_division
**                          SoldToParty             = c_sold_to
**                          PurchaseOrderByCustomer = |{ o-ShopifyOrderId ALPHA = OUT }| ) )
**          CREATE BY \_Item FIELDS ( Product RequestedQuantity )
**          WITH VALUE #( ( %cid_ref = lv_cid
**                          %target  = VALUE #( ( %cid              = |{ lv_cid }_I1|
**                                                Product           = CONV #( o-Sku )
**                                                RequestedQuantity = o-LineItemQuantity ) ) ) )
**        MAPPED   DATA(ls_mapped_so)
**        FAILED   DATA(ls_failed_so)
**        REPORTED DATA(ls_reported_so).
**
**      IF ls_failed_so-salesorder IS NOT INITIAL OR ls_failed_so-salesorderitem IS NOT INITIAL.
**        DATA(lv_text) = COND string(
**          WHEN ls_reported_so-salesorder IS NOT INITIAL
**          THEN ls_reported_so-salesorder[ 1 ]-%msg->if_message~get_text( )
**          WHEN ls_reported_so-salesorderitem IS NOT INITIAL
**          THEN ls_reported_so-salesorderitem[ 1 ]-%msg->if_message~get_text( )
**          ELSE `Sales order creation failed` ).
**        set_status( uuid = o-Uuid status = lif_status=>error text = lv_text ).
**      ELSE.
**        APPEND VALUE #( uuid = o-Uuid pid = ls_mapped_so-salesorder[ 1 ]-%pid )
**          TO lcl_buffer=>pending.
**        set_status( uuid = o-Uuid status = lif_status=>pending
**                    text = `Sales order creation in progress` ).
**      ENDIF.
**    ENDLOOP.
**
**    READ ENTITIES OF zi_shopify_order IN LOCAL MODE
**      ENTITY ShopifyOrder ALL FIELDS WITH CORRESPONDING #( keys )
**      RESULT DATA(result_orders).
**    result = VALUE #( FOR r IN result_orders ( %tky = r-%tky %param = r ) ).
**  ENDMETHOD.
**
**  METHOD updateSalesOrder.
**    READ ENTITIES OF zi_shopify_order IN LOCAL MODE
**      ENTITY ShopifyOrder ALL FIELDS WITH CORRESPONDING #( keys )
**      RESULT DATA(orders).
**
**    LOOP AT orders INTO DATA(o) WHERE SalesOrder IS NOT INITIAL.
**      READ ENTITIES OF i_salesordertp
**        ENTITY SalesOrder BY \_Item
**          FIELDS ( Product )
**          WITH VALUE #( ( SalesOrder = o-SalesOrder ) )
**        RESULT DATA(lt_items).
**
**      MODIFY ENTITIES OF i_salesordertp
**        ENTITY SalesOrderItem
**          UPDATE FIELDS ( RequestedQuantity )
**          WITH VALUE #( FOR it IN lt_items WHERE ( Product = o-Sku )
**                        ( SalesOrder        = it-SalesOrder
**                          SalesOrderItem    = it-SalesOrderItem
**                          RequestedQuantity = o-LineItemQuantity ) )
**        FAILED   DATA(ls_failed_so)
**        REPORTED DATA(ls_reported_so).
**
**      IF ls_failed_so-salesorderitem IS NOT INITIAL.
**        set_status( uuid = o-Uuid status = lif_status=>error text = `Sales order update failed` ).
**      ELSE.
**        set_status( uuid = o-Uuid status = lif_status=>success
**                    text = |Sales order { o-SalesOrder } updated| ).
**      ENDIF.
**    ENDLOOP.
**
**    READ ENTITIES OF zi_shopify_order IN LOCAL MODE
**      ENTITY ShopifyOrder ALL FIELDS WITH CORRESPONDING #( keys )
**      RESULT DATA(result_orders).
**    result = VALUE #( FOR r IN result_orders ( %tky = r-%tky %param = r ) ).
**  ENDMETHOD.
**
**  METHOD cancelSalesOrder.
**    READ ENTITIES OF zi_shopify_order IN LOCAL MODE
**      ENTITY ShopifyOrder ALL FIELDS WITH CORRESPONDING #( keys )
**      RESULT DATA(orders).
**
**    LOOP AT orders INTO DATA(o) WHERE SalesOrder IS NOT INITIAL.
**      READ ENTITIES OF i_salesordertp
**        ENTITY SalesOrder BY \_Item
**          FIELDS ( SalesOrderItem )
**          WITH VALUE #( ( SalesOrder = o-SalesOrder ) )
**        RESULT DATA(lt_items).
**
**      MODIFY ENTITIES OF i_salesordertp
**        ENTITY SalesOrderItem
**          UPDATE FIELDS ( SalesDocumentRjcnReason )
**          WITH VALUE #( FOR it IN lt_items
**                        ( SalesOrder              = it-SalesOrder
**                          SalesOrderItem          = it-SalesOrderItem
**                          SalesDocumentRjcnReason = c_reject_rsn ) )
**        FAILED   DATA(ls_failed_so)
**        REPORTED DATA(ls_reported_so).
**
**      IF ls_failed_so-salesorderitem IS NOT INITIAL.
**        set_status( uuid = o-Uuid status = lif_status=>error text = `Sales order cancel failed` ).
**      ELSE.
**        set_status( uuid = o-Uuid status = lif_status=>success
**                    text = |Sales order { o-SalesOrder } cancelled| ).
**      ENDIF.
**    ENDLOOP.
**
**    READ ENTITIES OF zi_shopify_order IN LOCAL MODE
**      ENTITY ShopifyOrder ALL FIELDS WITH CORRESPONDING #( keys )
**      RESULT DATA(result_orders).
**    result = VALUE #( FOR r IN result_orders ( %tky = r-%tky %param = r ) ).
**  ENDMETHOD.
**
**  METHOD checkMandatory.
**    READ ENTITIES OF zi_shopify_order IN LOCAL MODE
**      ENTITY ShopifyOrder
**        FIELDS ( ShopifyOrderId Sku LineItemQuantity Method )
**        WITH CORRESPONDING #( keys )
**      RESULT DATA(orders).
**
**    LOOP AT orders INTO DATA(o).
**      IF o-ShopifyOrderId IS INITIAL.
**        APPEND VALUE #( %tky = o-%tky ) TO failed-shopifyorder.
**        APPEND VALUE #( %tky = o-%tky
**                        %msg = new_message_with_text(
**                                 severity = if_abap_behv_message=>severity-error
**                                 text     = `Shopify Order ID is mandatory` )
**                        %element-ShopifyOrderId = if_abap_behv=>mk-on )
**          TO reported-shopifyorder.
**      ENDIF.
**
**      " SKU is not required for EditOrder messages
**      IF o-Method <> 'EditOrder' AND o-Sku IS INITIAL.
**        APPEND VALUE #( %tky = o-%tky ) TO failed-shopifyorder.
**        APPEND VALUE #( %tky = o-%tky
**                        %msg = new_message_with_text(
**                                 severity = if_abap_behv_message=>severity-error
**                                 text     = `SKU is mandatory` )
**                        %element-Sku = if_abap_behv=>mk-on )
**          TO reported-shopifyorder.
**      ENDIF.
**
**      " CreateOrder: quantity > 0, all other methods: quantity >= 0
**      IF ( o-Method = 'CreateOrder' AND o-LineItemQuantity <= 0 ) OR o-LineItemQuantity < 0.
**        APPEND VALUE #( %tky = o-%tky ) TO failed-shopifyorder.
**        APPEND VALUE #( %tky = o-%tky
**                        %msg = new_message_with_text(
**                                 severity = if_abap_behv_message=>severity-error
**                                 text     = `Quantity must be > 0 for CreateOrder and >= 0 otherwise` )
**                        %element-LineItemQuantity = if_abap_behv=>mk-on )
**          TO reported-shopifyorder.
**      ENDIF.
**    ENDLOOP.
**  ENDMETHOD.
**
**  METHOD checkDuplicate.
**    READ ENTITIES OF zi_shopify_order IN LOCAL MODE
**      ENTITY ShopifyOrder
**        FIELDS ( ShopifyOrderId LineItemId Method UpdatedDate UpdatedTime )
**        WITH CORRESPONDING #( keys )
**      RESULT DATA(orders).
**
**    LOOP AT orders INTO DATA(o).
**      CHECK o-ShopifyOrderId IS NOT INITIAL.
**
**      " 1) duplicate already stored in the database:
**      "    same line of the same message (order, line item, method, updated date/time)
**      SELECT SINGLE uuid
**        FROM zshopify_order
**        WHERE id           = @o-ShopifyOrderId
**          AND line_item_id = @o-LineItemId
**          AND method       = @o-Method
**          AND updated_date = @o-UpdatedDate
**          AND updated_time = @o-UpdatedTime
**          AND uuid         <> @o-Uuid
**        INTO @DATA(lv_existing).
**
**      DATA(lv_duplicate) = xsdbool( sy-subrc = 0 ).
**
**      " 2) duplicate inside the same request (batch / changeset)
**      IF lv_duplicate = abap_false.
**        LOOP AT orders TRANSPORTING NO FIELDS
**             WHERE ShopifyOrderId = o-ShopifyOrderId AND LineItemId  = o-LineItemId
**               AND Method         = o-Method         AND UpdatedDate = o-UpdatedDate
**               AND UpdatedTime    = o-UpdatedTime    AND Uuid        < o-Uuid.   " only the later one is flagged
**          lv_duplicate = abap_true.
**          EXIT.
**        ENDLOOP.
**      ENDIF.
**
**      IF lv_duplicate = abap_true.
**        APPEND VALUE #( %tky = o-%tky ) TO failed-shopifyorder.
**        APPEND VALUE #( %tky = o-%tky
**                        %msg = new_message_with_text(
**                                 severity = if_abap_behv_message=>severity-error
**                                 text     = |Order { o-ShopifyOrderId ALPHA = OUT } with line item { o-LineItemId ALPHA = OUT } already exists for this { o-Method } message| )
**                        %element-ShopifyOrderId = if_abap_behv=>mk-on
**                        %element-LineItemId     = if_abap_behv=>mk-on )
**          TO reported-shopifyorder.
**      ENDIF.
**    ENDLOOP.
**  ENDMETHOD.
**
**  METHOD set_status.
**    MODIFY ENTITIES OF zi_shopify_order IN LOCAL MODE
**      ENTITY ShopifyOrder
**        UPDATE FIELDS ( SoStatus SoMessage )
**        WITH VALUE #( ( Uuid = uuid SoStatus = status SoMessage = text ) ).
**  ENDMETHOD.
**
**ENDCLASS.
**
***"* ---------------------------------------------------------------
**CLASS lsc_zi_shopify_order DEFINITION INHERITING FROM cl_abap_behavior_saver.
**  PROTECTED SECTION.
**    METHODS save_modified REDEFINITION.
***    METHODS cleanup       REDEFINITION.
**ENDCLASS.
**
**
**CLASS lsc_zi_shopify_order IMPLEMENTATION.
**
**  METHOD save_modified.
**    " Sales order number is assigned late: resolve it now and store it
**    LOOP AT lcl_buffer=>pending INTO DATA(p).
**      CONVERT KEY OF i_salesordertp
**        FROM p-pid
**        TO FINAL(final_key).
**
**      UPDATE zshopify_order
**        SET sales_order = @final_key-salesorder,
**            so_status   = @lif_status=>success,
**            so_message  = @( |Sales order { final_key-salesorder } created| )
**        WHERE uuid = @p-uuid.
**    ENDLOOP.
**
**    " replaces the cleanup method
**    CLEAR lcl_buffer=>pending.
**  ENDMETHOD.
**
**ENDCLASS.
**

