-- Admin can change a confirmed booking's service and/or time, and check a client out after their visit.
alter table public.bookings add column if not exists completed_at timestamptz;
alter table public.bookings add column if not exists checkout_note text;

-- Change service and/or slot. Keeps the slot calendar and the maintenance allowance correct.
create or replace function public.admin_update_booking(p_booking uuid, p_service text default null, p_slot uuid default null)
returns json language plpgsql security definer set search_path = public as $$
declare b public.bookings; m public.memberships; s public.slots; new_service text; new_date date; w record; used int; had_maint boolean;
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  select * into b from public.bookings where id = p_booking for update;
  if not found then raise exception 'booking not found'; end if;
  if b.status not in ('pending','confirmed') then raise exception 'only upcoming bookings can be changed (this one is %)', b.status; end if;
  new_service := coalesce(nullif(trim(p_service), ''), b.service);
  new_date := b.booking_date;

  -- Move to another time.
  if p_slot is not null and p_slot is distinct from b.slot_id then
    select * into s from public.slots where id = p_slot for update;
    if not found then raise exception 'that time slot no longer exists'; end if;
    if s.booked or s.is_blocked then raise exception 'that time is already taken or blocked'; end if;
    update public.slots set booked = true where id = s.id;
    if b.slot_id is not null then update public.slots set booked = false where id = b.slot_id; end if;
    new_date := s.slot_date;
    update public.bookings set slot_id = s.id, booking_date = s.slot_date, booking_time = s.slot_time where id = b.id;
  end if;

  update public.bookings set service = new_service, updated_at = now() where id = b.id;

  -- Maintenance allowance: only confirmed bookings hold one (pending ones are counted when approved).
  if b.status = 'confirmed' then
    select * into m from public.memberships where client_id = b.client_id order by created_at desc limit 1;
    select exists(select 1 from public.benefit_redemptions where booking_id = b.id and kind = 'maintenance') into had_maint;
    if had_maint then
      delete from public.benefit_redemptions where booking_id = b.id and kind = 'maintenance';
    end if;
    if public.hhc_is_maintenance(new_service) and m.id is not null then
      select * into w from public.hhc_window(m.package, m.created_at::date, 'maintenance', coalesce(new_date, current_date));
      select count(*) into used from public.benefit_redemptions where membership_id = m.id and kind = 'maintenance' and period_start = w.window_start;
      if used >= w.allowed then
        raise exception 'This client has already used her maintenance service for % to %. Choose another service or a date after %.',
          to_char(w.window_start,'DD Mon'), to_char(w.window_end,'DD Mon YYYY'), to_char(w.window_end,'DD Mon');
      end if;
      insert into public.benefit_redemptions(membership_id, client_id, booking_id, kind, period_start, period_end, service, created_by)
      values (m.id, m.client_id, b.id, 'maintenance', w.window_start, w.window_end, new_service, auth.email());
    end if;
  end if;

  select * into b from public.bookings where id = p_booking;
  return json_build_object('id', b.id, 'service', b.service, 'booking_date', b.booking_date, 'booking_time', b.booking_time, 'slot_id', b.slot_id, 'status', b.status);
end $$;

-- Check a client out once their appointment has happened: records the visit.
create or replace function public.admin_checkout_booking(p_booking uuid, p_note text default null)
returns json language plpgsql security definer set search_path = public as $$
declare b public.bookings;
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  select * into b from public.bookings where id = p_booking for update;
  if not found then raise exception 'booking not found'; end if;
  if b.status <> 'confirmed' then raise exception 'only confirmed bookings can be checked out (this one is %)', b.status; end if;
  if b.booking_date is not null and b.booking_date > current_date then raise exception 'this appointment is on % — you can check out on the day', to_char(b.booking_date,'DD Mon'); end if;
  update public.bookings set status = 'completed', completed_at = now(), checkout_note = nullif(trim(coalesce(p_note,'')), ''), updated_at = now() where id = b.id;
  return json_build_object('id', b.id, 'status', 'completed');
end $$;

-- Undo a check-out done by mistake.
create or replace function public.admin_undo_checkout(p_booking uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  update public.bookings set status = 'confirmed', completed_at = null where id = p_booking and status = 'completed';
end $$;

revoke all on function public.admin_update_booking(uuid, text, uuid) from public, anon;
revoke all on function public.admin_checkout_booking(uuid, text) from public, anon;
revoke all on function public.admin_undo_checkout(uuid) from public, anon;
grant execute on function public.admin_update_booking(uuid, text, uuid) to authenticated;
grant execute on function public.admin_checkout_booking(uuid, text) to authenticated;
grant execute on function public.admin_undo_checkout(uuid) to authenticated;
