import os
from pathlib import Path
from uuid import UUID, uuid4

import psycopg
from fastapi import Depends, FastAPI, Form, HTTPException, Request
from fastapi.responses import RedirectResponse, PlainTextResponse
from fastapi.templating import Jinja2Templates
from psycopg.rows import dict_row

app = FastAPI(title="Покупатели")
templates = Jinja2Templates(directory=Path(__file__).parent / "templates")


def connect():
    return psycopg.connect(os.environ["DATABASE_URL"], row_factory=dict_row, connect_timeout=5)


@app.exception_handler(psycopg.OperationalError)
async def unavailable(request, error):
    return PlainTextResponse("Нет связи с головным офисом. Проверьте подключение.", status_code=503)


def page(request, template, status=200, **values):
    return templates.TemplateResponse(request=request, name=template, context=values, status_code=status)


@app.get("/")
def customers(request: Request, q: str = ""):
    with connect() as db:
        rows = db.execute("""
            SELECT customer_id, surname, name, patronym, email FROM customers
            WHERE strpos(lower(concat_ws(' ', surname, name, patronym, email)), lower(%s)) > 0
               OR %s = ''
            ORDER BY surname, name, customer_id
        """, (q, q)).fetchall()
    return page(request, "list.html", customers=rows, q=q)


@app.get("/customers/new")
def new(request: Request):
    return page(request, "form.html", customer={})


@app.get("/customers/{customer_id}")
def edit(request: Request, customer_id: UUID):
    with connect() as db:
        row = db.execute("SELECT * FROM customers WHERE customer_id=%s", (customer_id,)).fetchone()
    if row is None:
        raise HTTPException(404, "Покупатель не найден")
    return page(request, "form.html", customer=row)


def fields(surname: str = Form(""), name: str = Form(""), patronym: str = Form(""), email: str = Form("")):
    return dict(surname=surname.strip(), name=name.strip(), patronym=patronym.strip() or None, email=email.strip())


def save(request, data, customer_id=None):
    error = None
    status = 422
    if not all(data[key] for key in ("surname", "name", "email")):
        error = "Заполните фамилию, имя и email."
    elif any(len(value or "") > (200 if key == "email" else 50) for key, value in data.items()):
        error = "Превышена допустимая длина поля."
    else:
        params = dict(data, customer_id=customer_id or uuid4())
        try:
            with connect() as db:
                if customer_id is None:
                    db.execute("""INSERT INTO customers (customer_id, surname, name, patronym, email)
                                  VALUES (%(customer_id)s, %(surname)s, %(name)s, %(patronym)s, %(email)s)""", params)
                else:
                    cur = db.execute("""UPDATE customers SET surname=%(surname)s, name=%(name)s,
                                        patronym=%(patronym)s, email=%(email)s WHERE customer_id=%(customer_id)s""", params)
                    if cur.rowcount == 0:
                        raise HTTPException(404, "Покупатель не найден")
            return RedirectResponse(f"/customers/{params['customer_id']}", status_code=303)
        except psycopg.errors.UniqueViolation:
            error, status = "Этот email уже принадлежит другому покупателю.", 409
    return page(request, "form.html", status, customer=dict(data, customer_id=customer_id), error=error)


@app.post("/customers/new")
def create(request: Request, data: dict = Depends(fields)):
    return save(request, data)


@app.post("/customers/{customer_id}")
def update(request: Request, customer_id: UUID, data: dict = Depends(fields)):
    return save(request, data, customer_id)
