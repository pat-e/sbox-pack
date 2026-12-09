"use strict";
// The login form (index.html says how it works). XMLHttpRequest, because
// fetch() cannot hand the browser a user name and password for its basic
// auth login. X-Sbox-Login: 1 tells nginx this is the form's check: it then
// asks for the login (401) instead of sending the request back to this form,
// so a wrong password reads as 401 here and the browser shows no popup.
const panel = new URL("../", window.location.href).pathname; // "/panel/"
const form = document.getElementById("login");
const msg = document.getElementById("msg");
const button = form.querySelector("button");

form.addEventListener("submit", (ev) => {
  ev.preventDefault();
  button.disabled = true;
  msg.textContent = "";
  const xhr = new XMLHttpRequest();
  xhr.onload = () => {
    if (xhr.status === 200) {
      window.location.replace(panel);
      return;
    }
    button.disabled = false;
    if (xhr.status === 401) {
      msg.textContent = "Wrong user name or password.";
      form.password.select();
    } else {
      msg.textContent = `The server answered ${xhr.status}. Try again in a minute.`;
    }
  };
  xhr.onerror = () => {
    button.disabled = false;
    msg.textContent = "No answer from the server (blocked by fail2ban after too many wrong passwords?).";
  };
  try {
    xhr.open("GET", panel, true, form.username.value, form.password.value);
    xhr.setRequestHeader("X-Sbox-Login", "1");
    xhr.send();
  } catch (e) {
    button.disabled = false;
    msg.textContent = "Could not send login request.";
  }
});
