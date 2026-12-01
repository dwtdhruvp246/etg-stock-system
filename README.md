# ETG Stock & Dispatch

[Open Stock & Dispatch](https://dwtdhruvp246.github.io/etg-stock-system/)

The static app in `dist/` uses Supabase Auth and the Supabase Data API. The database starts empty.

## Supabase setup

1. Apply the SQL files in [supabase/migrations](supabase/migrations) in timestamp order. They create the stock tables, access policies and movement validation.
2. In **Authentication → Sign In / Providers**, switch off **Allow new users to sign up** and anonymous sign-ins. Keep the email/password provider enabled.
3. Under **Authentication → Users**, create the user manually with an email and password. Copy the user's ID.
4. In SQL Editor, assign the user one role. Replace the example UUID and select the role from the table below.

```sql
insert into public.etg_stock_users (user_id, access_role)
values ('00000000-0000-0000-0000-000000000000', 'full_access')
on conflict (user_id) do update set access_role = excluded.access_role;
```

| Role | Stock workspace | Depot orders |
| --- | --- | --- |
| Full Access (`full_access`) | View and manage | View all, create, edit, delete, update status, print and save PDF |
| View Only (`view_only`) | View | View all |
| Depot Only (`depot_only`) | — | Create and view own orders, correct rejected items on returned orders, and mark sent orders received |
| Depot Manager (`depot_manager`) | View | Check stock by warehouse, review individual items, return orders for adjustment, and update status |
| Stock Manager (`stock_manager`) | View and manage | View all |

Remove both the user's role and any depot assignment to revoke app access.

Add warehouses first, then stock, clients and transporters. Removing stock or a directory entry uses archiving. Voiding a movement reverses its balance and keeps the original entry in the register. Correct posted quantities by voiding and re-entering the movement.

Adding a stock item with one or more packages records an opening Stock Received transaction. The opening balance must round to at least 0.001 MT. Enter zero packages to list a material with no stock so depots can still request it.

- **Warehouse transfer.** Choose **Transfer Out** or **Transfer In**, then select the sending and receiving warehouses. Both warehouse balances update together.
- **Loose truck receipt.** Choose **Stock Received**, set **Load type** to **Bulk (loose)**, and enter the net weighbridge weight in MT.
- **Production.** Select the finished product, warehouse and raw materials used, then enter the finished weight. The app records loss as total raw material weight minus finished weight. Choose warehouse stock to add the finished product, or direct dispatch and enter a customer and truck registration to send it out without increasing warehouse stock.
- **Repacking.** Set up separate material codes for the source packaging and the finished bags in Stock Management. Choose **Repacking**, select the warehouse and both codes, then enter the number and weight of the finished bags. The same tonnage is deducted from the source and added to the finished material. Both entries appear under **Repacking** in the Transaction Register and Stock Movement Report.

## Depot orders

Create the supervisor in **Authentication → Users** and assign the `depot_only` role above. In **Table Editor → depot_supervisors**, enter their Auth user ID in `user_id`, the depot name in `depot`, and the depot’s official number in `depot_number`. Use the same name and number for every supervisor at that depot. You can also save the assignment in SQL Editor.

```sql
insert into public.depot_supervisors (user_id, depot, depot_number)
values ('00000000-0000-0000-0000-000000000000', 'Willowvale Depot', 1)
on conflict (user_id) do update
set depot = excluded.depot, depot_number = excluded.depot_number;
```

Each depot has its own order sequence. Willowvale (1) starts at **DO1-001**, Msasa (2) at **DO2-001**, and Chinhoyi (3) at **DO3-001**. Orders placed by Full Access staff use the selected depot’s sequence. The number is assigned when the order is placed. Editing or deleting an order does not reuse its number. Previously issued **DO-** references stay valid.

Depot Only users can see their own orders and the product catalog. An explicit app role takes precedence over a depot assignment. Orders use the server submission timestamp and display it in Central Africa Time. Orders start as **Pending**. Full Access and Depot Manager can change the status to **Preparing**, **Sent**, or **Received**, or correct a status. Full Access can print and save orders as PDFs from the order detail. Order changes leave warehouse balances alone.

In a pending or preparing order, Depot Managers and Full Access users can select an item to see current stock by warehouse and open its stock history. Use the tick to approve an item or the cross to reject it. If any item is rejected, send the order back for adjustment. The supervisor who placed the order can open it under **Sent back for adjustment**, change the quantity or replace each rejected item, and resubmit. Approved items and items still awaiting review are locked during adjustment. The same order number returns to **Pending** with the corrected items ready for review. Only pending and preparing orders are included in outstanding totals.

Depot Managers and Full Access users can assign a **Pickup point** to each item on a pending or preparing order. The selector lists warehouses with a positive stock balance for that material and packaging and shows how many MT each holds. Save the selections with the review, or choose **Save & download Excel** to save and export in one step. The **Pickup Point** column in the workbook shows the assigned warehouse on each item’s row.

## Hosting

Serve `dist/` over HTTPS. The project is set in `dist/supabase-config.js`. Use only a browser publishable or legacy anon key in this file. If the host uses a separate sharing gate, staff also need access through the host.

The app includes the pinned Supabase JavaScript browser bundle in `dist/vendor/`. If you change Supabase projects, also update the allowed API origin in the Content Security Policy in `dist/index.html`.

The current adapter stores one versioned stock snapshot and checks for changes about every 12 seconds. Writes are atomic. Report and stock pagination is client-side, so this storage model should be revisited for high transaction volumes.

## Depot catalog and remarks

Depot orders use the active materials in Stock Management. Use the separate Product Name, Material Code or SAP Name search fields. Selecting a material fills all three fields and shows total recorded stock across warehouses. The order calculates MT from the package weight when available. Liquid packaging uses 1 L = 1 kg. For example, one 250 ml bottle is 0.00025 MT and twenty 5 L containers total 0.10 MT. Enter MT manually if the packaging has no configured weight.

When the entered quantity exceeds available stock, including zero stock, select **Request the stock shortfall** before placing the order. Orders and exports flag these lines as item requests, and the database records the available MT at submission. Add new materials to Stock Management with a zero balance to make them selectable.

Full Access and Depot Manager can open an order, choose Edit remarks, and save remarks for each item. Excel export includes the depot at the top, order details, and Material Code, Product, Packaging Type (UOM), Quantity, MT, Average Sales (Daily), System Stock, Physical Stock, Remarks. Existing order item snapshots are preserved.
