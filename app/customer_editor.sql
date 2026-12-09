-- Выполнить один раз на HQ, пароль задать через команду psql \password.
CREATE ROLE customer_editor LOGIN;
GRANT CONNECT ON DATABASE bd_klt TO customer_editor;
GRANT USAGE ON SCHEMA public TO customer_editor;
GRANT SELECT, INSERT ON public.customers TO customer_editor;
GRANT UPDATE (surname, name, patronym, email) ON public.customers TO customer_editor;
