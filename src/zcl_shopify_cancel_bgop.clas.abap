" =====================================================================================
" ZCL_SHOPIFY_CANCEL_BGOP (NEW) - background operation (bgPF) for one Shopify cancel.
" Started by:
"   - the RAP saver (cancelOrder / CancelOrder record), after our save is committed
"   - ZCL_OBD_CREATED_HANDLER (goods issue posted on an order with a cancel request)
" Runs ZCL_SHOPIFY_ORDER_REVERSAL (invoice -> goods issue + delivery -> item rejection) and
" writes the result to so_status / so_message of the CancelOrder rows of the Shopify ID.
" "Uncontrolled": this class commits itself (the reversal uses COMMIT ENTITIES).
" Monitor: Fiori app "Monitor Background Processes" (bgPF) if a run does not show up.
" =====================================================================================
CLASS zcl_shopify_cancel_bgop DEFINITION
  PUBLIC FINAL CREATE PUBLIC.

  PUBLIC SECTION.
    INTERFACES if_bgmc_op_single_tx_uncontr.

    METHODS constructor
      IMPORTING iv_id          TYPE zshopify_order-id
                iv_sales_order TYPE zshopify_order-sales_order.

    "! Start a background cancel. Caller must commit afterwards
    "! (RAP saver: the framework commits; event handler: see ZCL_OBD_CREATED_HANDLER).
    CLASS-METHODS start
      IMPORTING iv_id          TYPE zshopify_order-id
                iv_sales_order TYPE zshopify_order-sales_order
      RETURNING VALUE(rv_error) TYPE string.

  PRIVATE SECTION.
    DATA mv_id          TYPE zshopify_order-id.
    DATA mv_sales_order TYPE zshopify_order-sales_order.
ENDCLASS.


CLASS zcl_shopify_cancel_bgop IMPLEMENTATION.

  METHOD constructor.
    mv_id          = iv_id.
    mv_sales_order = iv_sales_order.
  ENDMETHOD.


  METHOD start.
    TRY.
        DATA(lo_process) = cl_bgmc_process_factory=>get_default( )->create( ).
        lo_process->set_name( |Shopify cancel { iv_id }| ).
        lo_process->set_operation_tx_uncontrolled(
          NEW zcl_shopify_cancel_bgop( iv_id = iv_id iv_sales_order = iv_sales_order ) ).
        lo_process->save_for_execution( ).
      CATCH cx_bgmc INTO DATA(lx).
        rv_error = lx->get_text( ).
    ENDTRY.
  ENDMETHOD.


  METHOD if_bgmc_op_single_tx_uncontr~execute.
    DATA lv_status  TYPE zshopify_order-so_status.
    DATA lv_message TYPE zshopify_order-so_message.

    " Sales order with leading zeros for the reversal class (67 -> 0000000067)
    DATA(lv_so) = CONV i_salesorder-salesorder( |{ condense( CONV string( mv_sales_order ) ) ALPHA = IN WIDTH = 10 }| ).

    DATA(ls_result) = NEW zcl_shopify_order_reversal( )->cancel_invoice( lv_so ).

    lv_status  = COND #( WHEN ls_result-success = abap_true THEN 'S' ELSE 'E' ).
    lv_message = COND #( WHEN ls_result-success = abap_true
                         THEN |Cancelled: { ls_result-message }|
                         ELSE |Cancel failed: { ls_result-message }| ).   " cut to 255 by the type

    UPDATE zshopify_order
      SET so_status  = @lv_status,
          so_message = @lv_message
      WHERE id     = @mv_id
        AND method = 'CancelOrder'.
    COMMIT WORK.
  ENDMETHOD.

ENDCLASS.

